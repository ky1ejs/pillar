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
protocol GmailSearching: Sendable {
    /// The threads Gmail finds for `text` as typed, as inbox rows, newest first. Runs off the main thread.
    func search(_ text: String) async throws -> [InboxThread]
}

extension GmailThreadSearch: GmailSearching {
    func search(_ text: String) async throws -> [InboxThread] {
        try await threads(matching: text)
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
/// once, newest first. With All Mail off, Gmail is never asked. When Gmail can't be reached or fails, the stored
/// results stay and `gmailState` says so; it is never shown as an error.
///
/// A search session starts when the field is first used and ends with Cancel, when the field loses focus with
/// nothing in it, or when the text is cleared while the field has no focus. The switch is off at the start of every session, never remembered.
///
/// Nothing here logs the search text: it is mail-adjacent (decision 0061). It goes to Gmail only, in the request.
@Observable @MainActor
final class SearchModel {
    /// What the inbox shows for the search.
    enum Phase: Equatable {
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
    enum GmailState: Equatable {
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
    var text = "" {
        didSet {
            guard text != oldValue else { return }
            // Emptied with no focus (the clear button after opening a result or scrolling): the session is over,
            // so the switch turns off here, whichever way the text was emptied (FR-29).
            if text.isEmpty, !isEditing, !isEnding { end() } else { run() }
        }
    }

    /// The All Mail switch: on, the search looks through every stored thread but those in Trash or Spam, and asks
    /// Gmail too (FR-29); off, through inbox threads only (FR-28).
    var allMail = false {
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
    /// The threads Gmail found, and for which search.
    private var gmailResults: (search: Int, threads: [InboxThread]) = (0, [])
    private(set) var gmailState = GmailState.notAsked

    /// Set while `end()` resets the state, so the resets start no search and don't end the session again.
    @ObservationIgnored private var isEnding = false
    @ObservationIgnored private let searcher: any MailSearching
    @ObservationIgnored private let gmail: (any GmailSearching)?
    @ObservationIgnored private let gmailDelay: Duration
    /// Counts the searches started, so an answer that isn't the newest's is dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var asking: Task<Void, Never>?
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
    var showsResults: Bool { Self.hasWord(text) }

    /// Whether a search session is open, so the field offers Cancel.
    var isActive: Bool { isEditing || !text.isEmpty }

    /// The threads to show: the stored search's, with Gmail's for the same search merged in, each thread once (the
    /// stored row wins), newest first.
    var results: [InboxThread] {
        guard gmailResults.search == storedSearch, !gmailResults.threads.isEmpty else { return storedResults }
        return Self.merge(storedResults, gmailResults.threads)
    }

    var phase: Phase {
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

    /// The field gained or lost focus. Losing it with nothing typed ends the session.
    func setEditing(_ editing: Bool) {
        isEditing = editing
        if !editing, text.isEmpty { end() }
    }

    /// Ends the session: Cancel, sign-out and a UI test's scenario switch. The text empties, the switch turns
    /// off and any running search's answer is dropped.
    func end() {
        isEnding = true
        defer { isEnding = false }
        isEditing = false
        text = ""
        allMail = false
        stop()
        storedResults = []
        storedPhase = .inbox
    }

    /// Text with a letter or digit in it: the store splits the text into words at every other character, so text
    /// with none finds nothing (decision 0056).
    static func hasWord(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    /// Cancels the running searches, drops their answers and Gmail's results.
    private func stop() {
        running?.cancel()
        running = nil
        asking?.cancel()
        asking = nil
        generation += 1
        gmailResults = (0, [])
        gmailState = .notAsked
    }

    private func run() {
        let shownBefore = phase
        stop()
        let current = generation
        guard showsResults else {
            storedResults = []
            storedPhase = .inbox
            return
        }
        // From no results too, so the placeholder doesn't answer for a search that hasn't finished.
        if shownBefore == .inbox || shownBefore == .failed || shownBefore == .noResults {
            storedResults = []
            storedPhase = .searching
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
        guard allMail, let gmail else { return }
        gmailState = .asking
        let delay = gmailDelay
        asking = Task { [weak self] in
            let answer: Result<[InboxThread], any Error>
            do {
                try await Task.sleep(for: delay)
                answer = .success(try await gmail.search(text))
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
            storedResults = threads
            storedPhase = threads.isEmpty ? .noResults : .results
        case .failure(let error):
            // The error's type only: its description could carry the query.
            log.error("search failed: \(String(describing: type(of: error)), privacy: .public)")
            storedResults = []
            storedPhase = .failed
        }
    }

    private func finishGmail(_ search: Int, _ answer: Result<[InboxThread], any Error>) {
        // A newer search, or the session's end, came since this one started: its answer is for other text.
        guard search == generation else { return }
        asking = nil
        switch answer {
        case .success(let threads):
            gmailResults = (search, threads)
            gmailState = .answered
        case .failure(let error):
            // No connection, or Gmail refused: the stored results stand. The error's type only, as above.
            log.notice("Gmail search failed: \(String(describing: type(of: error)), privacy: .public)")
            gmailState = .unavailable
        }
    }
}
