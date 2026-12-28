import Foundation
import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import Pillar

/// Compose's suggestions from Contacts (PILLAR-207, decision 0105), with `FakeContacts`' made-up people on
/// example.com, never the simulator's own Contacts.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ContactsSuggestionTests {
    static let mayaChen = RecipientSuggestion(name: "Maya Chen", address: "maya@example.com")
    static let studioMaya = RecipientSuggestion(name: "Maya Chen", address: "mchen@studio.example.com")
    static let mayPatel = RecipientSuggestion(name: "May Patel", address: "may@example.com")
    /// Stored mail's people for "may", in the lookup's rank.
    static let stored = [studioMaya, mayPatel, mayaChen]
    static let okafor = RecipientSuggestion(name: "Maya Okafor", address: "maya.okafor@example.com")
    static let mayra = RecipientSuggestion(name: "Mayra Lindqvist", address: "mayra@example.com")
    static let mayraWork = RecipientSuggestion(name: "Mayra Lindqvist", address: "mayra.lindqvist@work.example.com")

    private func model(_ contacts: FakeContacts, stored: [RecipientSuggestion] = stored,
                       sender: any MailSender = FakeMailSender()) throws -> ComposeModel {
        ComposeModel(
            store: try ComposeFixture.store(), sender: sender, drafts: .temporary(),
            cache: FakeAttachmentCache(), suggest: { _ in stored }, contacts: contacts)
    }

    /// Waits, a turn at a time, for `condition`, for up to about 2 seconds.
    private func settle(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // MARK: The four states

    /// Never asked: opening, typing, saving and sending ask nothing and read nothing; the list ends with the row.
    @Test func neverAskedOffersTheRowAndAsksNothingByItself() async throws {
        let contacts = FakeContacts()
        let sender = HeldSender()
        let model = try model(contacts, sender: sender)
        #expect(model.contactsAccess == .notAsked)
        model.focusMoved(to: .to)
        model.to = "may"
        #expect(try await settle { !model.suggestions.isEmpty })
        #expect(model.offersContacts)
        #expect(model.suggestions == Self.stored)
        model.to = "maya@example.com"
        model.subject = "Lunch"
        model.body = "Hi"
        // Each change is kept in the local draft as it is made.
        model.focusMoved(to: .body)
        let send = Task { await model.send() }
        #expect(try await settle { sender.calls == 1 })
        sender.release()
        await send.value
        #expect(contacts.requests == 0)
        #expect(contacts.reads == 0)
        #expect(contacts.access == .notAsked)
    }

    /// The row shows only with people from stored mail, so an entry no one matches never covers the rows below.
    @Test func theRowShowsOnlyWithStoredMailsPeople() async throws {
        let contacts = FakeContacts()
        let model = try model(contacts, stored: [])
        model.focusMoved(to: .cc)
        model.cc = "zed"
        try await Task.sleep(for: .milliseconds(50))
        #expect(!model.offersContacts)
        #expect(model.suggestions.isEmpty && model.suggestionsField == nil)
        #expect(contacts.reads == 0 && contacts.requests == 0)
    }

    /// With the row, the list still shows at most 8 rows: 7 people and the row.
    @Test func theRowIsOneOfTheEightRows() async throws {
        let many = (1...12).map { RecipientSuggestion(name: "Maya \($0)", address: "maya\($0)@example.com") }
        let model = try model(FakeContacts(), stored: many)
        model.focusMoved(to: .to)
        model.to = "maya"
        #expect(try await settle { !model.suggestions.isEmpty })
        #expect(model.offersContacts)
        #expect(model.suggestions == Array(many.prefix(7)))
    }

    /// A tap on the row asks once; allowed, the row goes and contacts follow stored mail's people.
    @Test func aTapAsksAndAllowedAddsContacts() async throws {
        let contacts = FakeContacts()
        let model = try model(contacts)
        model.focusMoved(to: .to)
        model.to = "may"
        #expect(try await settle { model.offersContacts })
        await model.askForContacts()
        #expect(contacts.requests == 1)
        #expect(model.contactsAccess == .allowed)
        #expect(try await settle { model.suggestions.count == 6 })
        #expect(!model.offersContacts)
        // Maya Chen's maya@example.com is in both, and shows once, at stored mail's rank.
        #expect(model.suggestions == Self.stored + [Self.okafor, Self.mayraWork, Self.mayra])
        await model.askForContacts()
        #expect(contacts.requests == 1)
    }

    @Test func allowedShowsContactsWithNoRow() async throws {
        let model = try model(FakeContacts(access: .allowed))
        model.focusMoved(to: .to)
        model.to = "may"
        #expect(try await settle { model.suggestions.count == 6 })
        #expect(!model.offersContacts)
        #expect(model.suggestions == Self.stored + [Self.okafor, Self.mayraWork, Self.mayra])
    }

    @Test func limitedShowsContactsWithNoRow() async throws {
        let contacts = FakeContacts(access: .limited, people: [FakeContacts.people[1]])
        let model = try model(contacts)
        model.focusMoved(to: .bcc)
        model.bcc = "maya"
        #expect(try await settle { model.suggestions.count == 4 })
        #expect(!model.offersContacts)
        #expect(model.suggestions == Self.stored + [Self.okafor])
    }

    /// Denied: no row, no read, and stored mail's people as before.
    @Test func deniedShowsStoredMailAsBefore() async throws {
        let contacts = FakeContacts(access: .denied)
        let model = try model(contacts)
        model.focusMoved(to: .to)
        model.to = "may"
        #expect(try await settle { !model.suggestions.isEmpty })
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.suggestions == Self.stored)
        #expect(!model.offersContacts)
        #expect(contacts.reads == 0 && contacts.requests == 0)
    }

    /// Denied at the prompt: the row goes and nothing else changes.
    @Test func deniedAtThePromptRemovesOnlyTheRow() async throws {
        let contacts = FakeContacts(answer: .denied)
        let model = try model(contacts)
        model.focusMoved(to: .to)
        model.to = "may"
        #expect(try await settle { model.offersContacts })
        await model.askForContacts()
        #expect(model.contactsAccess == .denied)
        #expect(try await settle { !model.offersContacts })
        #expect(model.suggestions == Self.stored)
        #expect(model.suggestionsField == .to)
        #expect(contacts.reads == 0)
    }

    /// A pick of a contact's address becomes a chip like any stored person's.
    @Test func aContactIsPickedLikeAnyone() async throws {
        let model = try model(FakeContacts(access: .allowed), stored: [])
        model.focusMoved(to: .to)
        model.to = "theo"
        #expect(try await settle { !model.suggestions.isEmpty })
        #expect(model.suggestions == [RecipientSuggestion(name: "Theo Brandt", address: "theo@example.com")])
        model.pick(model.suggestions[0])
        #expect(model.to == "theo@example.com")
        #expect(model.list(.to).chips.map(\.text) == ["theo@example.com"])
        #expect(model.list(.to).entry.isEmpty)
    }

    // MARK: Slow Contacts

    /// A slow Contacts never holds up stored mail's rows: they show first, and contacts join them after.
    @Test func storedMailShowsBeforeASlowContacts() async throws {
        let model = try model(FakeContacts(access: .allowed, delay: .milliseconds(500)))
        model.focusMoved(to: .to)
        model.to = "may"
        #expect(try await settle { !model.suggestions.isEmpty })
        #expect(model.suggestions == Self.stored)
        #expect(try await settle { model.suggestions.count == 6 })
    }

    /// While the next read runs, the contacts the last one found that still match stay in the list.
    @Test func theLastContactsStayWhileTheNextReadRuns() async throws {
        let model = try model(FakeContacts(access: .allowed, delay: .milliseconds(300)))
        model.focusMoved(to: .to)
        model.to = "may"
        #expect(try await settle { model.suggestions.count == 6 })
        model.to = "mayr"
        #expect(try await settle { model.suggestions.contains(Self.okafor) == false })
        #expect(model.suggestions == Self.stored + [Self.mayraWork, Self.mayra])
    }

    /// PILLAR-333: Next ends the lookup of the field it leaves, so a late Contacts answer for Cc's entry doesn't
    /// show its list under Cc after Next, and leaves the Bcc row the cursor moves to in place.
    @Test func aLateContactsAnswerAfterNextShowsNoListAndKeepsTheNextRow() async throws {
        let model = try model(FakeContacts(access: .allowed, delay: .milliseconds(300)), stored: [])
        model.toggleCopyFields()
        model.focusMoved(to: .cc)
        model.cc = "may"
        let (next, rowComes) = model.moveToNextField(from: .cc)
        #expect(next == .bcc && !rowComes)
        #expect(model.focused == .bcc)
        try await Task.sleep(for: .milliseconds(600))
        #expect(model.suggestions.isEmpty && model.suggestionsField == nil, "A late answer showed under Cc")
        #expect(model.isShown(.bcc) && !model.isUnderSuggestions(.bcc))
    }

    /// PILLAR-333: Next from a field whose list covers the next row says the row comes only once the list goes.
    @Test func nextUnderTheListSaysTheRowComesOnTheNextTurn() async throws {
        let model = try model(FakeContacts(access: .denied))
        model.focusMoved(to: .to)
        model.to = "may"
        #expect(try await settle { model.suggestionsField == .to })
        let (next, rowComes) = model.moveToNextField(from: .to)
        #expect(next == .subject && rowComes)
        #expect(model.suggestionsField == nil && !model.isUnderSuggestions(.subject))
    }

    /// PILLAR-333: a cancelled lookup cancels the Contacts read it started off the main thread, which then stops,
    /// rather than reading the whole of Contacts after a newer keystroke.
    @Test func aCancelledLookupCancelsItsContactsRead() async throws {
        let started = Mutex(false)
        let lookup = Task {
            await LiveContacts.offMainCancellably {
                started.withLock { $0 = true }
                let deadline = ContinuousClock.now + .seconds(5)
                while !Task.isCancelled, ContinuousClock.now < deadline { usleep(1_000) }
                return Task.isCancelled
            }
        }
        #expect(try await settle { started.withLock { $0 } })
        lookup.cancel()
        #expect(await lookup.value, "The read ran on after its lookup was cancelled")
    }

    // MARK: The merge

    @Test func storedMailKeepsItsRankAndContactsFollowByName() {
        let contacts = [Self.mayra, Self.okafor, RecipientSuggestion(name: "Maya Chen", address: "MAYA@example.com")]
        #expect(ComposeModel.merge(stored: Self.stored, contacts: contacts, limit: 8)
            == Self.stored + [Self.okafor, Self.mayra])
    }

    @Test func aContactWithSeveralAddressesIsOneRowEach() {
        #expect(ComposeModel.merge(stored: [], contacts: [Self.mayra, Self.mayraWork, Self.mayra], limit: 8)
            == [Self.mayraWork, Self.mayra])
    }

    @Test func theMergeShowsAtMostTheLimit() {
        let many = (1...10).map { RecipientSuggestion(name: "Contact \($0)", address: "c\($0)@example.com") }
        let merged = ComposeModel.merge(stored: Self.stored, contacts: many, limit: 8)
        #expect(merged.count == 8)
        #expect(Array(merged.prefix(3)) == Self.stored)
        #expect(merged[3].name == "Contact 1" && merged[4].name == "Contact 2")
    }

    // MARK: The match

    @Test func aContactMatchesAsStoredMailsPeopleDo() {
        let name = "Mayra Lindqvist"
        let address = "mayra.lindqvist@work.example.com"
        #expect(ContactMatch.matches("may", name: name, address: address))
        #expect(ContactMatch.matches("LIND", name: name, address: address))
        #expect(ContactMatch.matches("mayra.l", name: name, address: address))
        #expect(ContactMatch.matches("work", name: name, address: address))
        #expect(ContactMatch.matches("Mayra Lin", name: name, address: address))
        #expect(ContactMatch.matches("  Mayra ", name: name, address: address))
        #expect(!ContactMatch.matches("ayra", name: name, address: address))
        #expect(!ContactMatch.matches("example", name: name, address: address))
        #expect(!ContactMatch.matches("mayra bo", name: name, address: address))
        #expect(!ContactMatch.matches("", name: name, address: address))
        // Text with an `@` is the start of an address, so it matches no name.
        #expect(ContactMatch.matches("mayra.lindqvist@w", name: name, address: address))
        #expect(!ContactMatch.matches("lind@", name: name, address: address))
        // Ignoring diacritics, as the name index's tokenizer does.
        #expect(ContactMatch.matches("zoe", name: "Zoë Ångström", address: "zoe@example.com"))
        #expect(ContactMatch.matches("ang", name: "Zoë Ångström", address: "z@example.com"))
    }

    // MARK: The fake-data mode

    @Test func theFakeDataModesContactsComeFromItsArgument() async {
        #expect(FakeContacts(arguments: []).access == .notAsked)
        #expect(await FakeContacts(arguments: []).requestAccess() == .allowed)
        #expect(await FakeContacts(arguments: ["--pillar-fake-contacts=not-asked-denies"]).requestAccess() == .denied)
        #expect(FakeContacts(arguments: ["--pillar-fake-contacts=allowed"]).access == .allowed)
        #expect(FakeContacts(arguments: ["--pillar-fake-contacts=limited"]).access == .limited)
        #expect(FakeContacts(arguments: ["--pillar-fake-contacts=denied"]).access == .denied)
    }
}
