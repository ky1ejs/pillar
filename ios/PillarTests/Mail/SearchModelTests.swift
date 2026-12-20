import Foundation
import PillarStore
import Synchronization
import Testing
@testable import Pillar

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

/// Waits, a turn of the main actor at a time, until `condition` holds or about 5 seconds pass.
@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<500 where !condition() {
        try? await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SearchModelTests {
    @Test func typingShowsMatchingThreadsNewestFirstAndClearingShowsTheInbox() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        #expect(search.phase == .inbox && !search.showsResults)

        search.text = "tulip"
        #expect(search.showsResults)
        #expect(search.phase == .searching)
        await waitUntil { searcher.count == 1 }
        searcher.release(0)
        await waitUntil { search.phase == .results }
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
        await waitUntil { searcher.count == 1 }
        search.text = "garden"
        await waitUntil { searcher.count == 2 }
        #expect(searcher.query(0).text == "t" && searcher.query(1).text == "garden")

        // The newer search answers first.
        searcher.release(1)
        await waitUntil { search.phase == .results }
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
        await waitUntil { searcher.count == 1 }
        search.text = "tulips"
        await waitUntil { searcher.count == 2 }

        searcher.release(0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(search.phase == .searching && search.results.isEmpty, "The older answer was shown")
        searcher.release(1)
        await waitUntil { search.phase == .results }
        #expect(search.results.map(\.id) == ["t-tulips"])
    }

    @Test func aSearchThatFindsNothingSaysSo() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        search.text = "zeppelin"
        await waitUntil { searcher.count == 1 }
        searcher.release(0)
        await waitUntil { search.phase == .noResults }
        #expect(search.results.isEmpty)
    }

    @Test func aFailedSearchSaysSo() async throws {
        let searcher = HeldSearcher(store: try SearchFixture.store())
        let search = SearchModel(searcher: searcher)
        search.text = "tulip"
        await waitUntil { searcher.count == 1 }
        searcher.fail(0)
        await waitUntil { search.phase == .failed }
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
        await waitUntil { searcher.count == 1 }
        #expect(searcher.query(0).scope == .inbox)
        searcher.release(0)
        await waitUntil { search.phase == .noResults }

        search.allMail = true
        await waitUntil { searcher.count == 2 }
        #expect(searcher.query(1).scope == .everythingStored)
        searcher.release(1)
        await waitUntil { search.phase == .results }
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
        await waitUntil { searcher.count == 1 }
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
        await waitUntil { searcher.count == 1 }
        searcher.release(0)
        await waitUntil { search.phase == .noResults }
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
        await waitUntil { searcher.count == 1 }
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
        await waitUntil { search.phase == .noResults }
        search.text = "tulips"
        await waitUntil { onMain.withLock { $0.count } == 2 }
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
        await mail.eraseAll()
        #expect(mail.search.text.isEmpty && !mail.search.allMail && mail.search.phase == .inbox)
    }
}
