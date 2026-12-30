import Foundation
import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import MailFeature

/// A searcher that holds every search until the test releases it, in any order, and then answers it from a real
/// store, as the app's would.
private final class HeldSearcher: MailSearching {
    private struct Call {
        var text: String
        var scope: SearchScope
        var continuation: CheckedContinuation<[InboxThread], any Error>?
    }

    private let store: MailStore
    private let calls = Mutex<[Call]>([])

    init(store: MailStore) {
        self.store = store
    }

    func search(_ text: String, scope: SearchScope) async throws -> [InboxThread] {
        try await withCheckedThrowingContinuation { continuation in
            calls.withLock { $0.append(Call(text: text, scope: scope, continuation: continuation)) }
        }
    }

    var count: Int { calls.withLock { $0.count } }

    func query(_ index: Int) -> (text: String, scope: SearchScope) {
        calls.withLock { ($0[index].text, $0[index].scope) }
    }

    /// Answers the `index`th search with what the store finds for it.
    func release(_ index: Int) {
        let call = calls.withLock { calls in
            defer { calls[index].continuation = nil }
            return calls[index]
        }
        call.continuation?.resume(with: Result { try store.search(call.text, scope: call.scope) })
    }

    /// Fails the `index`th search.
    func fail(_ index: Int) {
        let continuation = calls.withLock { calls in
            defer { calls[index].continuation = nil }
            return calls[index].continuation
        }
        continuation?.resume(throwing: CancellationError())
    }

    /// Answers every search still held.
    func releaseAll() {
        for index in 0..<count { release(index) }
    }
}

/// Gmail's search, as a test drives it: every call is counted and held until the test answers or fails it.
private final class HeldGmail: GmailSearching {
    private struct Call {
        var text: String
        var pageToken: String?
        var continuation: CheckedContinuation<GmailSearchPage, any Error>?
    }

    private let calls = Mutex<[Call]>([])

    func search(_ text: String, pageToken: String?) async throws -> GmailSearchPage {
        try await withCheckedThrowingContinuation { continuation in
            calls.withLock { $0.append(Call(text: text, pageToken: pageToken, continuation: continuation)) }
        }
    }

    var count: Int { calls.withLock { $0.count } }

    func text(_ index: Int) -> String { calls.withLock { $0[index].text } }

    func pageToken(_ index: Int) -> String? { calls.withLock { $0[index].pageToken } }

    /// Answers the `index`th search with `threads` and `nextPage`, or fails it with `error`.
    func answer(
        _ index: Int, _ threads: [InboxThread] = [], nextPage: String? = nil, failing error: (any Error)? = nil
    ) {
        let continuation = calls.withLock { calls in
            defer { calls[index].continuation = nil }
            return calls[index].continuation
        }
        if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume(returning: GmailSearchPage(threads: threads, nextPageToken: nextPage))
        }
    }

    func answerAll() {
        for index in 0..<count { answer(index) }
    }
}

/// Made-up people on example.com: two inbox threads and an archived one, all with bodies.
private enum SearchFixture {
    static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    static let ines = EmailAddress(name: "Ines Varga", address: "ines@example.com")
    static let me = EmailAddress(name: "Sam Tester", address: "sam@example.com")

    static func message(_ id: String, thread: String, minutes: Double, from: EmailAddress, subject: String,
                        labels: Set<String> = [Label.inboxID]) -> Message {
        Message(id: id, threadID: thread, internalDate: Date(timeIntervalSince1970: 1_797_000_000 + minutes * 60),
                labelIDs: labels, snippet: "Snippet of \(id)",
                headers: MessageHeaders(subject: subject, from: from, to: [me]))
    }

    static func store() throws -> MailStore {
        let store = try MailStore.inMemory()
        let plain = { (text: String) in [MessagePart(partID: "0", mimeType: "text/plain", text: text, size: text.utf8.count)] }
        try store.apply(SyncBatch(
            messages: [
                message("m1", thread: "t-garden", minutes: 10, from: ada, subject: "Garden club minutes"),
                message("m2", thread: "t-tulips", minutes: 20, from: ada, subject: "Tulip order"),
                message("m3", thread: "t-trip", minutes: 30, from: ines, subject: "Train tickets", labels: []),
            ],
            bodyParts: [
                "m1": plain("The tulip bulbs arrive next week."), "m2": plain("Two dozen tulips, please."),
                "m3": plain("The tickets for the coast and the tulip fields are booked."),
            ],
            historyID: "100"))
        return store
    }
}

@MainActor
@Suite(.timeLimit(.minutes(10)))
struct SearchModelTests {
    @Test func typingShowsMatchingThreadsNewestFirstAndClearingShowsTheInbox() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        #expect(search.phase == .inbox && !search.showsResults)

        search.text = "tulip"
        #expect(search.showsResults)
        #expect(search.phase == .searching)
        try await waitForMail("the search to start") { searcher.count == 1 }
        searcher.release(0)
        try await waitForMail("the results") { search.phase == .results }
        #expect(search.results.map(\.id) == ["t-tulips", "t-garden"])

        search.text = ""
        #expect(!search.showsResults)
        #expect(search.phase == .inbox && search.results.isEmpty)
    }

    /// Each keystroke's search may finish in any order: only the newest one's answer is shown.
    @Test func aSlowerEarlierSearchNeverReplacesANewerOne() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        search.text = "t"
        try await waitForMail("the search to start") { searcher.count == 1 }
        search.text = "garden"
        try await waitForMail("the second search to start") { searcher.count == 2 }
        #expect(searcher.query(0).text == "t" && searcher.query(1).text == "garden")

        // The newer search answers first.
        searcher.release(1)
        try await waitForMail("the results") { search.phase == .results }
        #expect(search.results.map(\.id) == ["t-garden"])
        // The older, slower one, which would list another thread, comes after and changes nothing.
        searcher.release(0)
        for _ in 0..<20 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(search.results.map(\.id) == ["t-garden"])
        #expect(search.phase == .results)
    }

    @Test func anOlderAnswerIsDroppedWhileTheNewestStillRuns() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        search.text = "tulip"
        try await waitForMail("the search to start") { searcher.count == 1 }
        search.text = "tulips"
        try await waitForMail("the second search to start") { searcher.count == 2 }

        searcher.release(0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(search.phase == .searching && search.results.isEmpty, "The older answer was shown")
        searcher.release(1)
        try await waitForMail("the results") { search.phase == .results }
        #expect(search.results.map(\.id) == ["t-tulips"])
    }

    @Test func aSearchThatFindsNothingSaysSo() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        search.text = "zeppelin"
        try await waitForMail("the search to start") { searcher.count == 1 }
        searcher.release(0)
        try await waitForMail("no results") { search.phase == .noResults }
        #expect(search.results.isEmpty)
    }

    @Test func aFailedSearchSaysSo() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        search.text = "tulip"
        try await waitForMail("the search to start") { searcher.count == 1 }
        searcher.fail(0)
        try await waitForMail("the failure") { search.phase == .failed }
        #expect(search.results.isEmpty)
    }

    /// Text with no letter or digit searches for nothing, as the store finds nothing for it.
    @Test func textWithNoWordShowsTheInbox() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        search.text = " ?! "
        #expect(!search.showsResults && search.phase == .inbox)
        try await Task.sleep(for: .milliseconds(50))
        #expect(searcher.count == 0)
    }

    /// FR-28 and FR-29 in the model: the switch searches the inbox when off and everything stored when on, and runs
    /// the search again when flipped.
    @Test func theAllMailSwitchWidensTheSearch() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        search.text = "coast"
        try await waitForMail("the search to start") { searcher.count == 1 }
        #expect(searcher.query(0).scope == .inbox)
        searcher.release(0)
        try await waitForMail("no results") { search.phase == .noResults }

        search.allMail = true
        try await waitForMail("the second search to start") { searcher.count == 2 }
        #expect(searcher.query(1).scope == .everythingStored)
        searcher.release(1)
        try await waitForMail("the results") { search.phase == .results }
        #expect(search.results.map(\.id) == ["t-trip"])
    }

    /// FR-29: the clear button after the field lost focus (a result was opened, or the results scrolled) ends the
    /// session, so the next one starts with All Mail off.
    @Test func clearingAnUnfocusedFieldEndsTheSession() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        search.setEditing(true)
        search.text = "coast"
        search.allMail = true
        search.setEditing(false)
        search.text = ""
        #expect(!search.isActive && !search.allMail && search.phase == .inbox)
        search.setEditing(true)
        #expect(!search.allMail)
        searcher.releaseAll()
    }

    /// Ending a session with All Mail on starts no search for the text it is emptying.
    @Test func endingTheSessionStartsNoSearch() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        search.allMail = true
        search.text = "tulip"
        try await waitForMail("the search to start") { searcher.count == 1 }
        search.end()
        try await Task.sleep(for: .milliseconds(50))
        #expect(searcher.count == 1)
        searcher.releaseAll()
    }

    /// Turning All Mail on after a search that found nothing shows the searching state until the new search answers.
    @Test func allMailAfterNoResultsShowsSearching() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        search.text = "zeppelin"
        try await waitForMail("the search to start") { searcher.count == 1 }
        searcher.release(0)
        try await waitForMail("no results") { search.phase == .noResults }
        search.allMail = true
        #expect(search.phase == .searching)
        searcher.releaseAll()
    }

    /// The switch is off at every new session: Cancel ends one, and so does leaving the field empty.
    @Test func theAllMailSwitchIsOffAtEveryNewSession() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        search.setEditing(true)
        search.allMail = true
        search.text = "tulip"
        #expect(search.isActive)

        search.end()
        #expect(!search.allMail && search.text.isEmpty && !search.isActive && search.phase == .inbox)

        search.setEditing(true)
        #expect(!search.allMail)
        search.allMail = true
        search.setEditing(false)
        #expect(!search.allMail, "Leaving an empty field kept the switch on")

        // With text left in the field, leaving it (opening a result) keeps the session, switch and all.
        search.setEditing(true)
        search.allMail = true
        search.text = "tulip"
        search.setEditing(false)
        #expect(search.allMail && search.text == "tulip" && search.isActive)
        searcher.releaseAll()
    }

    /// An answer that comes after the session ended is dropped.
    @Test func anAnswerAfterTheSessionEndsIsDropped() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        search.text = "tulip"
        try await waitForMail("the search to start") { searcher.count == 1 }
        search.end()
        searcher.release(0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(search.phase == .inbox && search.results.isEmpty)
    }

    /// The store's search runs off the main thread, whoever asks.
    @Test func theStoredSearchRunsOffTheMainThread() async throws {
        let onMain = Mutex<[Bool]>([])
        let searcher = StoredMailSearch(read: { _, _ in
            onMain.withLock { $0.append(Thread.isMainThread) }
            return []
        })
        let search = SearchModel(searcher: searcher)
        search.text = "tulip"
        try await waitForMail("no results") { search.phase == .noResults }
        search.text = "tulips"
        try await waitForMail("the second search") { onMain.withLock { $0.count } == 2 }
        #expect(onMain.withLock { $0 } == [false, false])
    }

    /// FR-28, FR-29 and FR-30 over a real store: inbox threads only by default, the archived thread with All Mail,
    /// and no network involved.
    @Test func theStoredSearchFindsArchivedMailOnlyInAllMail() async throws {
        let searcher = StoredMailSearch(store: try SearchFixture.store())
        #expect(try await searcher.search("tulip", scope: .inbox).map(\.id) == ["t-tulips", "t-garden"])
        #expect(try await searcher.search("tulip", scope: .everythingStored).map(\.id)
            == ["t-trip", "t-tulips", "t-garden"])
        #expect(try await searcher.search("coast", scope: .inbox).isEmpty)
    }

    @Test func signingOutEndsTheSearch() async throws {
        let mail = MailModel(store: try SearchFixture.store(), syncer: ScriptedSyncer())
        mail.search.allMail = true
        mail.search.text = "tulip"
        try await mail.eraseAll()
        #expect(mail.search.text.isEmpty && !mail.search.allMail && mail.search.phase == .inbox)
    }

    // MARK: Gmail's search with All Mail on (FR-29, decision 0070)

    /// A row Gmail found for a thread the store doesn't hold, `minutes` after the fixture's base time.
    private static func gmailRow(_ id: String, minutes: Double, subject: String = "From Gmail") -> InboxThread {
        InboxThread(
            id: id, subject: subject, snippet: "Snippet of \(id)", senderNames: ["Ines Varga"],
            lastMessageDate: Date(timeIntervalSince1970: 1_797_000_000 + minutes * 60), messageCount: 1,
            isUnread: false)
    }

    /// Decision 0164: opening a result shows its row as read, in the stored rows and in Gmail's, with no new search.
    @Test func anOpenedResultShowsAsReadWithoutSearchingAgain() async throws {
        let gmail = HeldGmail()
        var stored = Self.gmailRow("t-stored", minutes: 50)
        var found = Self.gmailRow("t-found", minutes: 40)
        var other = Self.gmailRow("t-other", minutes: 30)
        stored.isUnread = true
        found.isUnread = true
        other.isUnread = true
        let rows = [stored]
        let search = SearchModel(searcher: StoredMailSearch(read: { _, _ in rows }), gmail: gmail, gmailDelay: .zero)
        search.allMail = true
        search.text = "tulip"
        try await waitForMail("Gmail to be asked") { gmail.count == 1 }
        gmail.answer(0, [found, other])
        try await waitForMail("Gmail's answer and the stored result") {
            search.gmailState == .answered && search.results.count == 3
        }

        search.markRead(threadID: "t-stored")
        search.markRead(threadID: "t-found")
        #expect(search.results.filter(\.isUnread).map(\.id) == ["t-other"])
        #expect(search.gmailState == .answered)
        #expect(gmail.count == 1)
    }

    /// A row kept from the previous text can be opened while the newer search runs. That search's answer, read before
    /// the open, doesn't bring the unread row back; the search after it is believed again.
    @Test func anAnswerFromBeforeTheOpenKeepsTheRowRead() async throws {
        let gmail = HeldGmail()
        var found = Self.gmailRow("t-found", minutes: 40)
        found.isUnread = true
        let search = SearchModel(searcher: StoredMailSearch(read: { _, _ in [] }), gmail: gmail, gmailDelay: .zero)
        search.allMail = true
        search.text = "tul"
        try await waitForMail("Gmail to be asked") { gmail.count == 1 }
        gmail.answer(0, [found])
        try await waitForMail("Gmail's answer") { search.gmailState == .answered }

        search.text = "tulip"
        try await waitForMail("Gmail to be asked again") { gmail.count == 2 }
        #expect(search.results.map(\.isUnread) == [true])
        search.markRead(threadID: "t-found")
        gmail.answer(1, [found])
        try await waitForMail("Gmail's answer") { search.gmailState == .answered }
        #expect(search.results.map(\.isUnread) == [false])

        search.text = "tulips"
        try await waitForMail("Gmail to be asked a third time") { gmail.count == 3 }
        gmail.answer(2, [found])
        try await waitForMail("Gmail's answer") { search.gmailState == .answered }
        #expect(search.results.map(\.isUnread) == [true])
    }

    /// FR-29: with All Mail on, the stored results show at once, with the quiet mark while Gmail is asked; Gmail's
    /// threads are merged in when they come, each thread once (the stored row wins), newest first.
    @Test func allMailShowsStoredResultsFirstAndMergesGmailsIn() async throws {
        let gmail = HeldGmail()
        let search = SearchModel(searcher: StoredMailSearch(store: try SearchFixture.store()), gmail: gmail, gmailDelay: .zero)
        search.allMail = true
        search.text = "tulip"
        try await waitForMail("the results") { search.phase == .results }
        #expect(search.results.map(\.id) == ["t-trip", "t-tulips", "t-garden"])
        try await waitForMail("Gmail to be asked") { gmail.count == 1 }
        #expect(gmail.text(0) == "tulip")
        #expect(search.gmailState == .asking)

        // Gmail finds a newer archived thread, an older one, and one the store holds, with its own row.
        gmail.answer(0, [Self.gmailRow("t-new", minutes: 40), Self.gmailRow("t-tulips", minutes: 99, subject: "Gmail's"),
                         Self.gmailRow("t-old", minutes: 5)])
        try await waitForMail("Gmail's answer") { search.gmailState == .answered }
        #expect(search.results.map(\.id) == ["t-new", "t-trip", "t-tulips", "t-garden", "t-old"])
        #expect(search.results.first { $0.id == "t-tulips" }?.subject == "Tulip order")
        #expect(search.phase == .results)
    }

    /// FR-29: Gmail's answer for text the user has since changed is never shown.
    @Test func aGmailAnswerForEarlierTextIsDropped() async throws {
        let gmail = HeldGmail()
        let search = SearchModel(searcher: StoredMailSearch(store: try SearchFixture.store()), gmail: gmail, gmailDelay: .zero)
        search.allMail = true
        search.text = "coast"
        try await waitForMail("Gmail to be asked") { gmail.count == 1 }
        search.text = "garden"
        try await waitForMail("Gmail to be asked again and the stored results") {
            gmail.count == 2 && search.phase == .results
        }

        gmail.answer(0, [Self.gmailRow("t-coast", minutes: 50)])
        try await Task.sleep(for: .milliseconds(100))
        #expect(search.results.map(\.id) == ["t-garden"], "Gmail's answer for the earlier text was shown")
        #expect(search.gmailState == .asking)

        gmail.answer(1, [Self.gmailRow("t-shed", minutes: 1)])
        try await waitForMail("Gmail's answer") { search.gmailState == .answered }
        #expect(search.results.map(\.id) == ["t-garden", "t-shed"])
    }

    /// FR-28: with All Mail off, Gmail is never asked, however the text changes.
    @Test func withAllMailOffGmailIsNeverAsked() async throws {
        let gmail = HeldGmail()
        let search = SearchModel(searcher: StoredMailSearch(store: try SearchFixture.store()), gmail: gmail, gmailDelay: .zero)
        for text in ["t", "tu", "tulip"] { search.text = text }
        try await waitForMail("the results") { search.phase == .results }
        try await Task.sleep(for: .milliseconds(100))
        #expect(gmail.count == 0)
        #expect(search.gmailState == .notAsked)

        // Turned on, it asks; turned off again, it drops that answer and asks no more.
        search.allMail = true
        try await waitForMail("Gmail to be asked") { gmail.count == 1 }
        search.allMail = false
        gmail.answer(0, [Self.gmailRow("t-new", minutes: 40)])
        try await Task.sleep(for: .milliseconds(100))
        #expect(gmail.count == 1 && search.gmailState == .notAsked)
        #expect(!search.results.contains { $0.id == "t-new" })
    }

    /// Keystrokes closer together than the delay ask Gmail once, for the last text.
    @Test func aBurstOfKeystrokesAsksGmailOnce() async throws {
        let gmail = HeldGmail()
        let search = SearchModel(
            searcher: StoredMailSearch(store: try SearchFixture.store()), gmail: gmail, gmailDelay: .milliseconds(300))
        search.allMail = true
        for text in ["t", "tu", "tul", "tulip"] { search.text = text }
        try await waitForMail("Gmail to be asked") { gmail.count == 1 }
        try await Task.sleep(for: .milliseconds(400))
        #expect(gmail.count == 1 && gmail.text(0) == "tulip")
        gmail.answerAll()
    }

    /// FR-30 with All Mail on: no connection, or a failed Gmail search, keeps the stored results and says they are
    /// from this iPhone only; it is never the failed state.
    @Test func whenGmailFailsTheStoredResultsStay() async throws {
        let gmail = HeldGmail()
        let search = SearchModel(searcher: StoredMailSearch(store: try SearchFixture.store()), gmail: gmail, gmailDelay: .zero)
        search.allMail = true
        search.text = "tulip"
        try await waitForMail("Gmail to be asked and the stored results") {
            gmail.count == 1 && search.phase == .results
        }
        gmail.answer(0, failing: URLError(.notConnectedToInternet))
        try await waitForMail("Gmail's failure") { search.gmailState == .unavailable }
        #expect(search.results.map(\.id) == ["t-trip", "t-tulips", "t-garden"])
        #expect(search.phase == .results)

        search.text = "zeppelin"
        try await waitForMail("Gmail to be asked again") { gmail.count == 2 }
        gmail.answer(1, failing: GmailError.http(status: 500))
        try await waitForMail("Gmail's failure") { search.gmailState == .unavailable }
        try await waitForMail("no results") { search.phase == .noResults }
    }

    /// Nothing on the phone matches: the search waits for Gmail before saying there is nothing, and shows what
    /// Gmail finds.
    @Test func noStoredMatchWaitsForGmail() async throws {
        let gmail = HeldGmail()
        let search = SearchModel(searcher: StoredMailSearch(store: try SearchFixture.store()), gmail: gmail, gmailDelay: .zero)
        search.allMail = true
        search.text = "pottery"
        try await waitForMail("Gmail to be asked") { gmail.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(search.phase == .searching)
        gmail.answer(0, [Self.gmailRow("t-pottery", minutes: 1)])
        try await waitForMail("the results") { search.phase == .results }
        #expect(search.results.map(\.id) == ["t-pottery"])

        search.text = "zeppelin"
        try await waitForMail("Gmail to be asked again") { gmail.count == 2 }
        gmail.answer(1)
        try await waitForMail("Gmail's answer") { search.gmailState == .answered }
        #expect(search.phase == .noResults)
    }

    /// Ending the session drops Gmail's answer.
    @Test func endingTheSessionDropsGmailsAnswer() async throws {
        let gmail = HeldGmail()
        let search = SearchModel(searcher: StoredMailSearch(store: try SearchFixture.store()), gmail: gmail, gmailDelay: .zero)
        search.allMail = true
        search.text = "tulip"
        try await waitForMail("Gmail to be asked") { gmail.count == 1 }
        search.end()
        gmail.answer(0, [Self.gmailRow("t-new", minutes: 40)])
        try await Task.sleep(for: .milliseconds(100))
        #expect(search.results.isEmpty && search.gmailState == .notAsked && search.phase == .inbox)
    }

    /// Gmail's rows stay while the next keystroke's search runs, so the list doesn't blank to the spinner, and are
    /// replaced when that search's Gmail answer arrives.
    @Test func gmailsRowsStayBetweenKeystrokes() async throws {
        let gmail = HeldGmail()
        let search = SearchModel(searcher: StoredMailSearch(store: try SearchFixture.store()), gmail: gmail, gmailDelay: .zero)
        search.allMail = true
        search.text = "pottery"
        try await waitForMail("Gmail to be asked") { gmail.count == 1 }
        gmail.answer(0, [Self.gmailRow("t-pottery", minutes: 1)])
        try await waitForMail("the results") { search.phase == .results }

        search.text = "pottery class"
        #expect(search.phase == .results && search.results.map(\.id) == ["t-pottery"])
        try await waitForMail("Gmail to be asked again") { gmail.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(search.phase == .results, "The list blanked while Gmail was asked again")
        #expect(search.results.map(\.id) == ["t-pottery"])
        #expect(search.gmailState == .asking)

        gmail.answer(1, [Self.gmailRow("t-class", minutes: 2)])
        try await waitForMail("Gmail's answer") { search.gmailState == .answered }
        #expect(search.results.map(\.id) == ["t-class"])

        // Turning All Mail off drops them at once.
        search.allMail = false
        #expect(!search.results.contains { $0.id == "t-class" })
    }

    /// FR-29: when Gmail has more, the results offer its next page; asking for it sends the token and merges the
    /// page in as the first was, each thread once, newest first. A failure keeps the rows and the offer.
    @Test func loadMoreMergesGmailsNextPage() async throws {
        let gmail = HeldGmail()
        let search = SearchModel(searcher: StoredMailSearch(store: try SearchFixture.store()), gmail: gmail, gmailDelay: .zero)
        search.allMail = true
        search.text = "tulip"
        try await waitForMail("Gmail to be asked and the stored results") {
            gmail.count == 1 && search.phase == .results
        }
        #expect(!search.offersMoreFromGmail)
        gmail.answer(0, [Self.gmailRow("t-new", minutes: 40)], nextPage: "page-2")
        try await waitForMail("Gmail's answer") { search.gmailState == .answered }
        #expect(search.offersMoreFromGmail)

        search.loadMoreFromGmail()
        try await waitForMail("Gmail to be asked again") { gmail.count == 2 }
        #expect(gmail.text(1) == "tulip" && gmail.pageToken(1) == "page-2")
        #expect(search.isLoadingMore)
        gmail.answer(1, failing: URLError(.notConnectedToInternet))
        try await waitForMail("the next page to load") { !search.isLoadingMore }
        #expect(search.loadingMoreFailed && search.offersMoreFromGmail)
        #expect(search.results.map(\.id) == ["t-new", "t-trip", "t-tulips", "t-garden"])

        search.loadMoreFromGmail()
        try await waitForMail("Gmail to be asked a third time") { gmail.count == 3 }
        #expect(gmail.pageToken(2) == "page-2")
        // The next page repeats a thread, has one the store holds and an older one.
        gmail.answer(2, [Self.gmailRow("t-new", minutes: 40), Self.gmailRow("t-tulips", minutes: 99),
                         Self.gmailRow("t-old", minutes: 5)])
        try await waitForMail("the next page to load") { !search.isLoadingMore }
        #expect(search.results.map(\.id) == ["t-new", "t-trip", "t-tulips", "t-garden", "t-old"])
        #expect(search.results.first { $0.id == "t-tulips" }?.subject == "Tulip order")
        #expect(!search.offersMoreFromGmail && !search.loadingMoreFailed)
    }

    /// A next page that arrives after the text changed is dropped, and the new search offers no more until Gmail
    /// answers it.
    @Test func aNextPageForEarlierTextIsDropped() async throws {
        let gmail = HeldGmail()
        let search = SearchModel(searcher: StoredMailSearch(store: try SearchFixture.store()), gmail: gmail, gmailDelay: .zero)
        search.allMail = true
        search.text = "tulip"
        try await waitForMail("Gmail to be asked") { gmail.count == 1 }
        gmail.answer(0, [Self.gmailRow("t-new", minutes: 40)], nextPage: "page-2")
        try await waitForMail("the offer of Gmail's next page") { search.offersMoreFromGmail }
        search.loadMoreFromGmail()
        try await waitForMail("Gmail to be asked again") { gmail.count == 2 }

        search.text = "garden"
        #expect(!search.offersMoreFromGmail && !search.isLoadingMore)
        try await waitForMail("Gmail to be asked a third time") { gmail.count == 3 }
        gmail.answer(1, [Self.gmailRow("t-late", minutes: 50)])
        gmail.answer(2, [Self.gmailRow("t-shed", minutes: 1)])
        try await waitForMail("both answers for the new text", seen: { "It shows \(search.results.map(\.id))." }) {
            search.results.map(\.id) == ["t-garden", "t-shed"]
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(search.results.map(\.id) == ["t-garden", "t-shed"])
    }
}
