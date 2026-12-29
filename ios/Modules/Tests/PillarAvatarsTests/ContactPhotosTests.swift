import CoreGraphics
import PillarContacts
import PillarStore
import SwiftUI
import Testing
@testable import PillarAvatars

/// The lookups of the iPhone contacts' photos (decision 0108), with `FakeContacts`' made-up people: Bruno has a photo,
/// Ada is a contact without one, and Sam is no contact.
@MainActor
@Suite(.timeLimit(.minutes(10)))
struct ContactPhotosTests {
    // MARK: Lookups

    /// The contact's address is `Bruno@Example.com`. One lookup answers for every spelling, and "no photo" is kept too.
    @Test func aPhotoIsFoundInAnyCaseAndLookedUpOnce() async {
        let contacts = FakeContacts(access: .allowed), photos = ContactPhotos(contacts: contacts)
        #expect(photos.photoInMemory(for: "bruno@example.com") == nil)
        for address in ["bruno@example.com", "BRUNO@example.com", "bruno@example.com"] {
            #expect(await photos.photo(for: address) != nil, "\(address)")
            #expect(photos.photoInMemory(for: address) != nil, "\(address)")
        }
        for address in ["ada@example.com", "sam@example.com", "ada@example.com", "sam@example.com"] {
            #expect(await photos.photo(for: address) == nil, "\(address)")
        }
        #expect(contacts.photoReads == ["bruno@example.com", "ada@example.com", "sam@example.com"])
    }

    /// Two avatars of one sender ask at once: one lookup answers both.
    @Test func avatarsOfOneSenderShareALookup() async throws {
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let first = Task { await photos.photo(for: "bruno@example.com") }
        let second = Task { await photos.photo(for: "Bruno@example.com") }
        try await contacts.waitForReads(1)
        try await wait("both avatars to ask") { Self.waiting(photos) == 2 }
        contacts.answer(Self.picture)
        #expect(await first.value != nil)
        #expect(await second.value != nil)
        #expect(contacts.reads == 1)
    }

    /// One of two avatars goes: the other still gets the photo. Once both have gone, the lookup is cancelled, and what it
    /// found isn't kept, so the next avatar looks again.
    @Test func aLookupIsCancelledOnlyOnceNoAvatarWaits() async throws {
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        func ask() -> Task<CGImage?, Never> { Task { await photos.photo(for: "bruno@example.com") } }
        let gone = ask(), stays = ask()
        try await contacts.waitForReads(1)
        try await wait("both avatars to ask") { Self.waiting(photos) == 2 }
        gone.cancel()
        try await wait("the avatar to go") { Self.waiting(photos) != 2 }
        #expect(contacts.cancelled == 0, "Cancelled for the avatar that stays")
        contacts.answer(Self.picture)
        #expect(await stays.value != nil)
        #expect(contacts.reads == 1)

        photos.drop()
        let both = [ask(), ask()]
        try await contacts.waitForReads(2)
        try await wait("both avatars to ask") { Self.waiting(photos) == 2 }
        for avatar in both { avatar.cancel() }
        try await wait("the lookup to be cancelled") { contacts.cancelled == 1 }
        contacts.answer(nil)
        for avatar in both { _ = await avatar.value }

        let next = ask()
        try await contacts.waitForReads(3)
        contacts.answer(Self.picture)
        #expect(await next.value != nil, "The cancelled lookup was kept as no photo")
    }

    @Test func aDropCancelsEveryLookup() async throws {
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let avatars = ["ada@example.com", "bruno@example.com", "sam@example.com"].map { address in
            Task { await photos.photo(for: address) }
        }
        try await contacts.waitForReads(3)
        photos.drop()
        try await wait("every lookup to be cancelled") { contacts.cancelled == 3 }
        contacts.answer(nil)
        for avatar in avatars { _ = await avatar.value }
    }

    // MARK: Access

    @Test(arguments: [ContactsAccess.notAsked, .denied])
    func withoutAccessNothingIsReadOrAsked(access: ContactsAccess) async {
        let contacts = FakeContacts(access: access), photos = ContactPhotos(contacts: contacts)
        #expect(await photos.photo(for: "bruno@example.com") == nil)
        #expect(photos.photoInMemory(for: "bruno@example.com") == nil)
        #expect(photos.access == access)
        #expect(contacts.photoReads.isEmpty)
        #expect(contacts.requests == 0)
    }

    @Test(arguments: [ContactsAccess.allowed, .limited])
    func withAccessPhotosShowUnasked(access: ContactsAccess) async {
        let contacts = FakeContacts(access: access), photos = ContactPhotos(contacts: contacts)
        #expect(await photos.photo(for: "bruno@example.com") != nil)
        #expect(contacts.requests == 0)
    }

    /// Settings' row asks once, and avatars look again after the answer.
    @Test(arguments: [ContactsAccess.allowed, .limited, .denied])
    func askingShowsThePromptOnceAndAvatarsLookAgain(answer: ContactsAccess) async {
        let contacts = FakeContacts(answer: answer), photos = ContactPhotos(contacts: contacts)
        let before = photos.version
        await photos.requestAccess()
        #expect(photos.access == answer)
        #expect(photos.version != before)
        #expect(await (photos.photo(for: "bruno@example.com") != nil) == answer.canRead)
        await photos.requestAccess()
        #expect(contacts.requests == 1)
    }

    /// Access given or taken back elsewhere, in compose or iOS Settings, is seen at the next check, which drops the
    /// kept results.
    @Test func aChangeOfAccessDropsTheKeptResults() async {
        let contacts = FakeContacts(access: .allowed), photos = ContactPhotos(contacts: contacts)
        #expect(await photos.photo(for: "bruno@example.com") != nil)
        let first = photos.version
        photos.checkAccess()
        #expect(photos.version == first, "Nothing changed, but the results were dropped")
        #expect(photos.photoInMemory(for: "bruno@example.com") != nil)

        contacts.setAccess(.denied)
        photos.checkAccess()
        #expect(photos.version != first)
        #expect(await photos.photo(for: "bruno@example.com") == nil)

        contacts.setAccess(.limited)
        photos.checkAccess()
        #expect(photos.photoInMemory(for: "bruno@example.com") == nil, "The photo outlived the access")
        #expect(await photos.photo(for: "bruno@example.com") != nil)
        #expect(contacts.photoReads.count == 2)
    }

    /// With limited access, Kyle can change which contacts Pillar may see: access stays limited and iOS says nothing. The
    /// next check looks again, for the contact he took away and the one he added.
    @Test func aCheckWithLimitedAccessDropsTheKeptResults() async {
        let contacts = FakeContacts(access: .limited, people: [Self.brunoWithPhoto]), photos = ContactPhotos(contacts: contacts)
        #expect(await photos.photo(for: "bruno@example.com") != nil)
        #expect(await photos.photo(for: "ada@example.com") == nil)
        contacts.change(to: [Self.adaWithPhoto], notifying: false)
        photos.checkAccess()
        #expect(photos.access == .limited)
        #expect(await photos.photo(for: "bruno@example.com") == nil, "The photo of a contact taken away stayed")
        #expect(await photos.photo(for: "ada@example.com") != nil, "The added contact has no photo")
    }

    // MARK: Changes

    /// iOS says that Contacts changed: a photo and a "none" are both looked up again.
    @Test func aChangeInContactsDropsTheKeptResults() async throws {
        let contacts = FakeContacts(access: .allowed), photos = ContactPhotos(contacts: contacts)
        #expect(await photos.photo(for: "bruno@example.com") != nil)
        #expect(await photos.photo(for: "ada@example.com") == nil)
        let before = photos.version
        contacts.change(to: [
            .init(name: "Ada Fernsby", addresses: ["ada@example.com"], photo: "contact-photo-maya"),
            .init(name: "Bruno Quill", addresses: ["bruno@example.com"]),
        ])
        try await wait("the kept results to be dropped") { photos.version != before }
        #expect(photos.photoInMemory(for: "bruno@example.com") == nil)
        #expect(await photos.photo(for: "bruno@example.com") == nil)
        #expect(await photos.photo(for: "ada@example.com") != nil)
    }

    /// A lookup that began before a drop answers after it: what it found isn't kept.
    @Test func aLookupFromBeforeADropIsNotKept() async throws {
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let old = Task { await photos.photo(for: "bruno@example.com") }
        try await contacts.waitForReads(1)
        photos.drop()
        contacts.answer(Self.picture)
        #expect(await old.value == nil)
        #expect(photos.photoInMemory(for: "bruno@example.com") == nil)

        let new = Task { await photos.photo(for: "bruno@example.com") }
        try await contacts.waitForReads(2)
        contacts.answer(nil)
        #expect(await new.value == nil)
    }

    // MARK: Drawing

    /// A photo three times as wide as it is tall, or as tall as it is wide: its middle fills the circle, its ends are
    /// cut off, and the corners outside the circle stay clear.
    @Test(arguments: [CGSize(width: 360, height: 120), CGSize(width: 120, height: 360)])
    func aPhotoIsCroppedToTheCircle(size: CGSize) async throws {
        let picture = TestImage.png(Int(size.width), Int(size.height)) { context in
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(origin: .zero, size: size))
            context.setFillColor(red: 0, green: 200.0 / 255, blue: 0, alpha: 1)
            context.fill(CGRect(x: (size.width - 120) / 2, y: (size.height - 120) / 2, width: 120, height: 120))
        }
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let lookup = Task { await photos.photo(for: "bruno@example.com") }
        try await contacts.waitForReads(1)
        contacts.answer(picture)
        try #require(await lookup.value != nil)
        let renderer = ImageRenderer(content: AvatarView(sender: EmailAddress(name: "Bruno Quill", address: "bruno@example.com"))
            .frame(width: 40, height: 40).environment(\.contactPhotos, photos))
        renderer.scale = 3
        let avatar = try Pixels(try #require(renderer.cgImage), scale: 3)
        let circle = try #require(avatar.bounds(Self.green))
        #expect(abs(circle.width - 40) <= 1 && abs(circle.height - 40) <= 1, "\(circle)")
        #expect(avatar.count(Color(hex: 0xFF0000)) == 0, "The photo's ends show")
        // A circle covers pi / 4 of its box, here 120 pixels across; a square would cover all 14,400.
        let covered = avatar.count(Self.green)
        #expect(abs(covered - 11_310) < 400, "\(covered) px")
    }

    // MARK: Helpers

    private static let brunoWithPhoto = FakeContacts.Person(
        name: "Bruno Quill", addresses: ["bruno@example.com"], photo: "contact-photo-bruno")
    private static let adaWithPhoto = FakeContacts.Person(
        name: "Ada Fernsby", addresses: ["ada@example.com"], photo: "contact-photo-maya")

    /// How many avatars wait for the one lookup that is out. Nil with none out.
    private static func waiting(_ photos: ContactPhotos) -> Int? {
        Mirror(reflecting: photos).descendant("lookups", 0, "value", "waiting") as? Int
    }

    private static let green = Color(hex: 0x00C800)
    private static let picture = TestImage.png(120, 120) { context in
        context.setFillColor(red: 0, green: 200.0 / 255, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
    }
}
