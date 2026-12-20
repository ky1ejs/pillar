import Foundation
import Observation
import PillarStore
import os

/// Where a search's threads come from. `StoredMailSearch` in the app, the store's full-text search (decision 0056);
/// tests pass one whose answers they hold and release.
///
/// The seam for asking Gmail (PILLAR-137): with All Mail on and a connection, a searcher that runs the stored
/// search and Gmail's beside it, and merges Gmail's threads after the stored ones, takes this one's place in
/// `MailModel`. `SearchModel` needs no change for it, since it only asks a searcher for a query's threads.
protocol MailSearching: Sendable {
    /// The threads matching `text` in `scope`, newest first. Runs off the main thread.
    func search(_ text: String, scope: SearchScope) async throws -> [InboxThread]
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

/// The inbox's search (decision 0061): the text as typed, the All Mail switch, and the threads the last search
/// found. Each change of either runs a new search; only the newest search's answer is shown, so a slower earlier
/// one never replaces it.
///
/// A search session starts when the field is first used and ends with Cancel, when the field loses focus with
/// nothing in it, or when the text is cleared while the field has no focus. The switch is off at the start of every session, never remembered.
///
/// Nothing here logs the search text: it is mail-adjacent (decision 0061).
@Observable @MainActor
final class SearchModel {
    /// What the inbox shows for the search.
    enum Phase: Equatable {
        /// The text has no word to search for: the inbox shows, as with no search.
        case inbox
        /// The first search of this text is running, and no earlier answer is shown.
        case searching
        /// The last search found threads (`results`).
        case results
        /// The last search found nothing.
        case noResults
        /// The last search failed.
        case failed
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

    /// The All Mail switch: on, the search looks through every stored thread but those in Trash or Spam (FR-29);
    /// off, through inbox threads only (FR-28).
    var allMail = false {
        didSet { if allMail != oldValue, !isEnding { run() } }
    }

    /// Whether the search field has focus.
    private(set) var isEditing = false
    private(set) var phase = Phase.inbox
    /// The threads the newest finished search found, newest first. Kept while a newer search runs, so the list
    /// doesn't blank between keystrokes.
    private(set) var results: [InboxThread] = []

    /// Set while `end()` resets the state, so the resets start no search and don't end the session again.
    @ObservationIgnored private var isEnding = false
    @ObservationIgnored private let searcher: any MailSearching
    /// Counts the searches started, so an answer that isn't the newest's is dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private let log = Logger(subsystem: "dev.kylejs.pillar", category: "search")

    init(searcher: any MailSearching) {
        self.searcher = searcher
    }

    var scope: SearchScope { allMail ? .everythingStored : .inbox }

    /// Whether the text has a word to search for, so the results show in place of the inbox.
    var showsResults: Bool { Self.hasWord(text) }

    /// Whether a search session is open, so the field offers Cancel.
    var isActive: Bool { isEditing || !text.isEmpty }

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
        running?.cancel()
        running = nil
        generation += 1
        results = []
        phase = .inbox
    }

    /// Text with a letter or digit in it: the store splits the text into words at every other character, so text
    /// with none finds nothing (decision 0056).
    static func hasWord(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    private func run() {
        generation += 1
        let current = generation
        running?.cancel()
        guard showsResults else {
            running = nil
            results = []
            phase = .inbox
            return
        }
        // From no results too, so the placeholder doesn't answer for a search that hasn't finished.
        if phase == .inbox || phase == .failed || phase == .noResults { phase = .searching }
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
    }

    private func finish(_ search: Int, _ answer: Result<[InboxThread], any Error>) {
        // A newer search, or the session's end, came since this one started.
        guard search == generation else { return }
        running = nil
        switch answer {
        case .success(let threads):
            results = threads
            phase = threads.isEmpty ? .noResults : .results
        case .failure(let error):
            // The error's type only: its description could carry the query.
            log.error("search failed: \(String(describing: type(of: error)), privacy: .public)")
            results = []
            phase = .failed
        }
    }
}
