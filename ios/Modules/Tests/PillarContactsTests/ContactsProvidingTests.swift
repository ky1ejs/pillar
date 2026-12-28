import Foundation
import ImageIO
import Synchronization
import Testing
@testable import PillarContacts

struct ContactsProvidingTests {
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

    /// PILLAR-333: a cancelled lookup cancels the Contacts read it started off the main thread, which then stops,
    /// rather than reading the whole of Contacts after a newer keystroke.
    @Test(.timeLimit(.minutes(1))) func aCancelledLookupCancelsItsContactsRead() async throws {
        let started = Mutex(false)
        let lookup = Task {
            await LiveContacts.offMainCancellably {
                started.withLock { $0 = true }
                let deadline = ContinuousClock.now + .seconds(5)
                while !Task.isCancelled, ContinuousClock.now < deadline { usleep(1_000) }
                return Task.isCancelled
            }
        }
        while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        lookup.cancel()
        #expect(await lookup.value, "The read ran on after its lookup was cancelled")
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

    @Test func theFakeMatchesAnyCaseAndGivesAPictureOnlyWhereThereIsOne() async throws {
        let contacts = FakeContacts(access: .allowed)
        for address in ["bruno@example.com", "Bruno@Example.com", "maya@example.com"] {
            let data = try #require(await contacts.photo(for: address), "\(address)")
            let image = CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            #expect(image?.width == 120 && image?.height == 120, "\(address)")
        }
        #expect(await contacts.photo(for: "ada@example.com") == nil)
        #expect(await contacts.photo(for: "runo@example.com") == nil)
    }
}
