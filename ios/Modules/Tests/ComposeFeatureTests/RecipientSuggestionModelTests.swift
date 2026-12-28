import Foundation
import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import Pillar

/// A recipient lookup that answers each text from a script, holding the texts it is told to until released.
private final class ScriptedLookup: Sendable {
    private let state = Mutex<(asked: [String], held: [String: CheckedContinuation<Void, Never>])>(([], [:]))
    private let answers: [String: [RecipientSuggestion]]
    private let holds: Set<String>

    init(_ answers: [String: [RecipientSuggestion]], holding holds: Set<String> = []) {
        self.answers = answers
        self.holds = holds
    }

    var asked: [String] { state.withLock { $0.asked } }

    func lookUp(_ text: String) async -> [RecipientSuggestion] {
        state.withLock { $0.asked.append(text) }
        if holds.contains(text) {
            await withCheckedContinuation { continuation in
                state.withLock { $0.held[text] = continuation }
            }
        }
        return answers[text] ?? []
    }

    func isHolding(_ text: String) -> Bool { state.withLock { $0.held[text] != nil } }

    func release(_ text: String) {
        let continuation = state.withLock { $0.held.removeValue(forKey: text) }
        continuation?.resume()
    }
}

/// Compose's recipient suggestions (`ComposeModel`'s lookup and pick, `RecipientSuggestionList`). Made-up people on
/// example.com.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct RecipientSuggestionModelTests {
    static let mayaChen = RecipientSuggestion(name: "Maya Chen", address: "maya@example.com")
    static let studioMaya = RecipientSuggestion(name: "Maya Chen", address: "mchen@studio.example.com")
    static let mayPatel = RecipientSuggestion(name: "May Patel", address: "may@example.com")
    static let mays = [mayaChen, studioMaya, mayPatel]

    private func model(_ lookup: ScriptedLookup) throws -> ComposeModel {
        ComposeModel(
            store: try ComposeFixture.store(), sender: FakeMailSender(), drafts: .temporary(),
            cache: FakeAttachmentCache(), suggest: { await lookup.lookUp($0) })
    }

    /// Waits, a turn at a time, for `condition`, for up to about 2 seconds.
    private func settle(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func theRowsKeepTheLookupsOrderUnderTheFieldWithTheCursor() async throws {
        let lookup = ScriptedLookup(["may": [Self.mayPatel, Self.studioMaya, Self.mayaChen]])
        let model = try model(lookup)
        model.focusMoved(to: .to)
        model.to = "may"
        #expect(try await settle { !model.suggestions.isEmpty })
        #expect(model.suggestions == [Self.mayPatel, Self.studioMaya, Self.mayaChen])
        #expect(model.suggestionsField == .to)
        #expect(lookup.asked == ["may"])
        // The rows below To are under the list; To isn't.
        #expect(!model.isUnderSuggestions(.to))
        #expect([.cc, .bcc, .subject, .body].allSatisfy(model.isUnderSuggestions))
    }

    @Test func atMostEightRowsShow() async throws {
        let many = (1...12).map { RecipientSuggestion(name: "Maya \($0)", address: "maya\($0)@example.com") }
        let model = try model(ScriptedLookup(["maya": many]))
        model.focusMoved(to: .cc)
        model.cc = "maya"
        #expect(try await settle { !model.suggestions.isEmpty })
        #expect(model.suggestions == Array(many.prefix(8)))
        #expect(model.suggestionsField == .cc)
        #expect(!model.isUnderSuggestions(.to) && model.isUnderSuggestions(.bcc))
    }

    /// The lookup is of the current entry, the text after the last separator, and not of an empty one.
    @Test func theLookupIsOfTheCurrentEntry() async throws {
        #expect(RecipientList(text: "ada@example.com, may").entry == "may")
        #expect(RecipientList(text: "ada@example.com;bru").entry == "bru")
        #expect(RecipientList(text: "ada@example.com, ").entry == "")
        #expect(RecipientList(text: "may").entry == "may")
        let lookup = ScriptedLookup(["may": Self.mays])
        let model = try model(lookup)
        model.focusMoved(to: .to)
        model.setEntry(.to, "ada@example.com, ")
        model.setEntry(.to, "may")
        #expect(try await settle { !model.suggestions.isEmpty })
        // The chip's address is looked up too, for its name (PILLAR-208); the entry's lookups are of "may" alone.
        #expect(lookup.asked.filter { !$0.contains("@") } == ["may"])
    }

    @Test func clearingTheEntryOrLeavingTheFieldRemovesTheList() async throws {
        let model = try model(ScriptedLookup(["may": Self.mays]))
        model.focusMoved(to: .to)
        model.to = "may"
        #expect(try await settle { !model.suggestions.isEmpty })
        model.to = ""
        #expect(model.suggestions.isEmpty && model.suggestionsField == nil)

        model.to = "may"
        #expect(try await settle { !model.suggestions.isEmpty })
        model.focusMoved(to: .subject)
        #expect(model.suggestions.isEmpty && model.suggestionsField == nil)
        #expect(!model.isUnderSuggestions(.body))
    }

    /// PILLAR-333: while the list shows, the "Not an address" line leaves out only the entry being typed; an earlier
    /// chip that isn't an address keeps its warning. Once the cursor leaves, the line names both.
    @Test func whileTheListShowsOnlyTheEntryBeingTypedLosesItsWarning() async throws {
        let model = try model(ScriptedLookup(["may": Self.mays]))
        model.focusMoved(to: .to)
        model.to = "cleo, may"
        #expect(try await settle { model.suggestionsField == .to })
        #expect(model.invalidRecipients(.to) == ["cleo", "may"])
        #expect(model.invalidRecipientsShown(.to) == ["cleo"])
        #expect(model.invalidRecipientsShown(.cc).isEmpty)
        model.focusMoved(to: .subject)
        #expect(model.invalidRecipientsShown(.to) == ["cleo", "may"])
    }

    /// A field without the cursor looks nothing up, and the subject and message never do.
    @Test func onlyTheRecipientFieldWithTheCursorLooksUp() async throws {
        let lookup = ScriptedLookup(["may": Self.mays])
        let model = try model(lookup)
        model.focusMoved(to: .cc)
        model.to = "may"
        model.focusMoved(to: .subject)
        model.subject = "may"
        try await Task.sleep(for: .milliseconds(50))
        #expect(lookup.asked.isEmpty)
        #expect(model.suggestions.isEmpty)
    }

    @Test func aTapPutsTheAddressInPlaceOfTheEntryAndKeepsTheField() async throws {
        let lookup = ScriptedLookup(["may": Self.mays])
        let model = try model(lookup)
        model.subject = "Weekend plans"
        model.body = "Hi Maya,"
        model.focusMoved(to: .to)
        model.to = "ada@example.com, may"
        #expect(try await settle { !model.suggestions.isEmpty })
        model.pick(Self.studioMaya)
        #expect(model.to == "ada@example.com, mchen@studio.example.com")
        #expect(model.list(.to).chips.map(\.text) == ["ada@example.com", "mchen@studio.example.com"])
        #expect(model.list(.to).entry.isEmpty)
        #expect(model.focused == .to)
        #expect(model.suggestions.isEmpty && model.suggestionsField == nil)
        #expect(model.subject == "Weekend plans" && model.body == "Hi Maya,")
        #expect(model.invalidRecipients(.to).isEmpty)
        // Another can be typed after it.
        model.setEntry(.to, "may")
        #expect(try await settle { !model.suggestions.isEmpty })
        model.pick(Self.mayPatel)
        #expect(model.to == "ada@example.com, mchen@studio.example.com, may@example.com")
    }

    /// An address typed in full isn't suggested back, so the rows below come back without a separator.
    @Test func anAddressTypedInFullIsNotSuggested() async throws {
        let longer = RecipientSuggestion(name: "May Patel", address: "may@example.com.example.net")
        let lookup = ScriptedLookup(["may@example.com": [Self.mayPatel], "MAY@example.com": [Self.mayPatel, longer]])
        let model = try model(lookup)
        model.focusMoved(to: .to)
        model.to = "may@example.com"
        #expect(try await settle { lookup.asked == ["may@example.com"] })
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.suggestions.isEmpty && model.suggestionsField == nil)
        model.to = "MAY@example.com"
        #expect(try await settle { model.suggestions == [longer] })
    }

    /// A slow lookup for an older keystroke answers after a newer one's: its rows never show.
    @Test func aSlowEarlierLookupIsDropped() async throws {
        let lookup = ScriptedLookup(["ma": [Self.mayPatel], "may": [Self.mayaChen]], holding: ["ma"])
        let model = try model(lookup)
        model.focusMoved(to: .to)
        model.to = "ma"
        #expect(try await settle { lookup.isHolding("ma") })
        model.to = "may"
        #expect(try await settle { model.suggestions == [Self.mayaChen] })
        lookup.release("ma")
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.suggestions == [Self.mayaChen])
    }

    /// The lookup the model gets by default is the store's, read off the main thread: mail stored from May Patel is
    /// suggested for "may".
    @Test func theDefaultLookupReadsTheStore() async throws {
        let store = try ComposeFixture.store()
        try store.apply(SyncBatch(messages: [Message(
            id: "m-may", threadID: "t-may", internalDate: Date(timeIntervalSince1970: 1_797_000_000),
            labelIDs: [Label.inboxID], snippet: "",
            headers: MessageHeaders(subject: "Book club", from: EmailAddress(name: "May Patel", address: "may@example.com"),
                                    to: [EmailAddress(name: "Sam Tester", address: "sam@example.com")]))]))
        let model = ComposeModel(store: store, sender: FakeMailSender(), drafts: .temporary(), cache: FakeAttachmentCache())
        model.focusMoved(to: .to)
        model.to = "may"
        #expect(try await settle { !model.suggestions.isEmpty })
        #expect(model.suggestions == [Self.mayPatel])
    }

    /// The store's lookup ranks the people the account emailed first (decision 0103): Maya Chen, whom Sam emailed,
    /// is listed above May Patel, who wrote since and was never emailed.
    @Test func anEmailedAddressIsListedAboveANewerSender() async throws {
        let store = try ComposeFixture.store()
        let sam = EmailAddress(name: "Sam Tester", address: "sam@example.com")
        try store.apply(SyncBatch(messages: [
            Message(
                id: "m-sent", threadID: "t-sent", internalDate: Date(timeIntervalSince1970: 1_796_000_000),
                labelIDs: [], snippet: "",
                headers: MessageHeaders(subject: "Lunch", from: sam,
                                        to: [EmailAddress(name: "Maya Chen", address: "maya@example.com")])),
            Message(
                id: "m-may", threadID: "t-may", internalDate: Date(timeIntervalSince1970: 1_797_000_000),
                labelIDs: [Label.inboxID], snippet: "",
                headers: MessageHeaders(subject: "Book club",
                                        from: EmailAddress(name: "May Patel", address: "may@example.com"), to: [sam])),
        ]))
        let model = ComposeModel(store: store, sender: FakeMailSender(), drafts: .temporary(), cache: FakeAttachmentCache())
        model.focusMoved(to: .to)
        model.to = "may"
        #expect(try await settle { model.suggestions.count == 2 })
        #expect(model.suggestions == [Self.mayaChen, Self.mayPatel])
    }

    // MARK: The list

    @Test func theListRenders() throws {
        try render(RecipientSuggestionList(suggestions: Self.mays + [
            RecipientSuggestion(name: "", address: "cleo@example.com"),
        ]) { _ in })
    }

    @Test func aRowShowsTheNameOverTheAddressAndReadsThemInThatOrder() {
        #expect(RecipientSuggestionList.lines(Self.studioMaya) == ("Maya Chen", "mchen@studio.example.com"))
        #expect(RecipientSuggestionList.accessibilityLabel(Self.studioMaya) == "Maya Chen, mchen@studio.example.com")
    }

    @Test func aPersonWithNoNameShowsTheAddressFirst() {
        let cleo = RecipientSuggestion(name: " ", address: "cleo@example.com")
        #expect(RecipientSuggestionList.lines(cleo) == ("cleo@example.com", nil))
        #expect(RecipientSuggestionList.accessibilityLabel(cleo) == "cleo@example.com")
    }
}
