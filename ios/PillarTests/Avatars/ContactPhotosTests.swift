import PillarStore
import PillarSync
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import Pillar

/// The iPhone contacts' photos in the avatars (decision 0107), with `FakeContacts`' made-up people: Bruno has a photo,
/// Ada is a contact without one, and Sam is no contact.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ContactPhotosTests {
    private static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    private static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    private static let sam = EmailAddress(name: "Sam Tester", address: "sam@example.com")
    /// The sky in Bruno's picture, which fills most of it.
    private static let sky = Color(hex: 0x00C8E6)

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

    @Test func theFakeMatchesAnyCaseAndGivesAPictureOnlyWhereThereIsOne() async throws {
        let contacts = FakeContacts(access: .allowed)
        for address in ["bruno@example.com", "Bruno@Example.com", "maya@example.com"] {
            let data = try #require(await contacts.photo(for: address), "\(address)")
            #expect(UIImage(data: data) != nil, "\(address)")
        }
        #expect(await contacts.photo(for: "ada@example.com") == nil)
        #expect(await contacts.photo(for: "runo@example.com") == nil)
    }

    /// Two avatars of one sender ask at once: one lookup answers both.
    @Test func avatarsOfOneSenderShareALookup() async throws {
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let first = Task { await photos.photo(for: "bruno@example.com") }
        let second = Task { await photos.photo(for: "Bruno@example.com") }
        try await contacts.waitForReads(1)
        for _ in 0..<20 { await Task.yield() }
        contacts.answer(Self.picture)
        #expect(await first.value != nil)
        #expect(await second.value != nil)
        #expect(contacts.reads == 1)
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

    @Test func signingOutDropsTheKeptResults() async throws {
        let mail = MailModel(
            store: try MailStore.inMemory(), syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(),
            sender: FakeMailSender(), drafts: .temporary(), contacts: FakeContacts(access: .allowed))
        let photos = try #require(mail.contactPhotos)
        #expect(await photos.photo(for: "bruno@example.com") != nil)
        try await mail.eraseAll()
        #expect(photos.photoInMemory(for: "bruno@example.com") == nil)
    }

    // MARK: Rendering

    /// The inbox row of a sender with a photo shows it and no initials; of one without, or of no contact, initials.
    @Test func aRowShowsThePhotoOnlyOfAContactWithOne() async throws {
        let photos = try await lookedUp(FakeContacts(access: .allowed))
        for sender in [Self.ada, Self.bruno, Self.sam] {
            let row = try pixels(of: InboxRow(thread: thread(from: sender)), photos)
            Attachment.record(try #require(row.image.pngData()), named: "contact-photo-row-\(sender.name).png")
            let hasPhoto = sender == Self.bruno
            #expect((row.count(Self.sky) > 1_000) == hasPhoto, "\(sender.name): \(row.count(Self.sky)) px of the photo")
            #expect((row.count(InitialsAvatar(sender: sender).color) > 1_000) != hasPhoto, "\(sender.name): wrong initials")
        }
    }

    /// A thread's messages from the three of them: one photo, two initials.
    @Test func aThreadShowsThePhotoOnlyOfAContactWithOne() async throws {
        let photos = try await lookedUp(FakeContacts(access: .allowed))
        let model = ThreadModel(threadID: "t", store: try MailStore.inMemory(), attachments: FakeAttachmentCache())
        let thread = try pixels(of: VStack(alignment: .leading) {
            ForEach([Self.ada, Self.bruno, Self.sam], id: \.address) { sender in
                MessageView(
                    item: ThreadMessage(message: message(from: sender), bodyParts: []), attachments: model.attachments,
                    opener: model.opener)
            }
        }, photos)
        Attachment.record(try #require(thread.image.pngData()), named: "contact-photo-thread.png")
        #expect(thread.count(Self.sky) > 1_000, "\(thread.count(Self.sky)) px of the photo")
        #expect(thread.count(InitialsAvatar(sender: Self.bruno).color) == 0, "Bruno's initials show beside his photo")
        for sender in [Self.ada, Self.sam] {
            #expect(thread.count(InitialsAvatar(sender: sender).color) > 1_000, "No initials for \(sender.name)")
        }
    }

    /// A photo sits in the initials' own circle at every text size, and the row is as tall with either.
    @Test(arguments: DynamicTypeSize.allCases)
    func aPhotoTakesTheInitialsCircleAndAddsNoHeight(size: DynamicTypeSize) async throws {
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        try await answer(contacts, photos, with: Self.picture)
        let view = InboxRow(thread: thread(from: Self.bruno)).environment(\.dynamicTypeSize, size)
        let with = try pixels(of: view, photos), without = try pixels(of: view, nil)
        let photo = try #require(with.bounds(Self.green), "No photo at \(size)")
        let initials = try #require(without.bounds(InitialsAvatar(sender: Self.bruno).color), "No initials at \(size)")
        let values = "\(size): photo \(photo), initials \(initials), row \(with.image.size) with it, \(without.image.size) without"
        #expect(with.image.size == without.image.size, "\(values)")
        for (a, b) in [(photo.minX, initials.minX), (photo.minY, initials.minY), (photo.maxX, initials.maxX), (photo.maxY, initials.maxY)] {
            #expect(abs(a - b) <= 1, "\(values)")
        }
    }

    /// A photo three times as wide as it is tall, or as tall as it is wide: its middle fills the circle, its ends are
    /// cut off, and the corners outside the circle stay clear.
    @Test(arguments: [CGSize(width: 360, height: 120), CGSize(width: 120, height: 360)])
    func aPhotoIsCroppedToTheCircle(size: CGSize) async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let picture = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor(Self.green).setFill()
            context.fill(CGRect(x: (size.width - 120) / 2, y: (size.height - 120) / 2, width: 120, height: 120))
        }
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        try await answer(contacts, photos, with: picture)
        let avatar = try pixels(of: AvatarView(sender: Self.bruno).frame(width: 40, height: 40), photos, width: 40)
        let circle = try #require(avatar.bounds(Self.green))
        #expect(abs(circle.width - 40) <= 1 && abs(circle.height - 40) <= 1, "\(circle)")
        #expect(avatar.count(.init(uiColor: .red)) == 0, "The photo's ends show")
        // A circle covers pi / 4 of its box, here 120 pixels across; a square would cover all 14,400.
        let covered = avatar.count(Self.green)
        #expect(abs(covered - 11_310) < 400, "\(covered) px")
    }

    // MARK: On screen

    /// A slow Contacts holds nothing up: the row is on screen with initials while the lookup is out, and changes to the
    /// photo when it answers. When access goes, so does the photo.
    @Test func aRowShowsInitialsUntilTheLookupReturns() async throws {
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: InboxRow(thread: thread(from: Self.bruno)).padding(40).environment(\.contactPhotos, photos))
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let initials = InitialsAvatar(sender: Self.bruno).color

        try await contacts.waitForReads(1)
        let waiting = try await shot(of: window) { $0.count(initials) > 500 }
        #expect(waiting.count(initials) > 500, "No initials while the lookup is out")
        #expect(waiting.count(Self.green) == 0)
        #expect(contacts.isHolding, "The lookup had answered already")

        contacts.answer(Self.picture)
        let answered = try await shot(of: window) { $0.count(Self.green) > 500 }
        #expect(answered.count(Self.green) > 500, "The photo didn't show")
        #expect(answered.count(initials) == 0, "The initials stayed")

        contacts.setAccess(.denied)
        photos.checkAccess()
        let denied = try await shot(of: window) { $0.count(initials) > 500 }
        #expect(denied.count(initials) > 500 && denied.count(Self.green) == 0, "The photo stayed without access")
    }

    // MARK: Helpers

    private static let green = Color(hex: 0x00C800)

    private static var picture: Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 120, height: 120), format: format).pngData { context in
            UIColor(green).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
        }
    }

    private func thread(from sender: EmailAddress) -> InboxThread {
        InboxThread(
            id: "t", subject: "Lunch on Friday", snippet: "Hi", senderNames: [sender.name],
            lastMessageDate: Date(timeIntervalSince1970: 1_797_000_000), messageCount: 1, isUnread: true,
            avatarSender: sender)
    }

    private func message(from sender: EmailAddress) -> Message {
        Message(
            id: "m", threadID: "t", internalDate: Date(timeIntervalSince1970: 1_797_000_000), labelIDs: [],
            snippet: "", headers: MessageHeaders(subject: "Lunch", from: sender, to: [Self.sam], cc: []))
    }

    /// `ImageRenderer` runs no task, so the photos it draws are looked up first.
    private func lookedUp(_ contacts: FakeContacts) async throws -> ContactPhotos {
        let photos = ContactPhotos(contacts: contacts)
        for sender in [Self.ada, Self.bruno, Self.sam] { _ = await photos.photo(for: sender.address) }
        return photos
    }

    private func answer(_ contacts: HeldContacts, _ photos: ContactPhotos, with picture: Data) async throws {
        let lookup = Task { await photos.photo(for: Self.bruno.address) }
        try await contacts.waitForReads(1)
        contacts.answer(picture)
        try #require(await lookup.value != nil)
    }

    private func pixels(of view: some View, _ photos: ContactPhotos?, width: CGFloat = 350) throws -> Pixels {
        let renderer = ImageRenderer(content: view.frame(width: width).environment(\.contactPhotos, photos))
        renderer.scale = 3
        return try Pixels(try #require(renderer.uiImage))
    }

    /// Draws `window` until `accept` takes it, or about 5 seconds pass; returns the last drawing.
    private func shot(of window: UIWindow, until accept: (Pixels) -> Bool) async throws -> Pixels {
        for _ in 0..<50 {
            let pixels = try draw(window)
            if accept(pixels) { return pixels }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try draw(window)
    }

    private func draw(_ window: UIWindow) throws -> Pixels {
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        return try Pixels(UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        })
    }
}

/// An allowed Contacts whose every photo read waits for `answer(_:)`.
private final class HeldContacts: ContactsProviding {
    private struct State {
        var access = ContactsAccess.allowed
        var reads = 0
        var waiting: [CheckedContinuation<Data?, Never>] = []
    }

    private let state = Mutex(State())

    var access: ContactsAccess { state.withLock { $0.access } }
    var reads: Int { state.withLock { $0.reads } }
    var isHolding: Bool { state.withLock { !$0.waiting.isEmpty } }

    func setAccess(_ access: ContactsAccess) { state.withLock { $0.access = access } }
    func requestAccess() async -> ContactsAccess { access }
    func people(matching text: String) async -> [RecipientSuggestion] { [] }
    func changes() -> AsyncStream<Void> { AsyncStream { _ in } }

    func photo(for address: String) async -> Data? {
        await withCheckedContinuation { continuation in
            state.withLock {
                $0.reads += 1
                $0.waiting.append(continuation)
            }
        }
    }

    /// Answers every read that waits.
    func answer(_ data: Data?) {
        let waiting = state.withLock { state in
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting { continuation.resume(returning: data) }
    }

    func waitForReads(_ count: Int) async throws {
        try await wait("photo read \(count)") { @MainActor in reads >= count }
    }
}

/// Waits for `condition`, and fails the test after about 10 seconds without it.
@MainActor
private func wait(_ what: Comment, until condition: @MainActor () -> Bool) async throws {
    for _ in 0..<1_000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    try #require(condition(), "Waited in vain for \(what)")
}

/// An image's pixels, to find a colour in.
private struct Pixels {
    let image: UIImage
    private let data: [UInt8]
    private let width: Int

    init(_ image: UIImage) throws {
        self.image = image
        let source = try #require(image.cgImage)
        width = source.width
        var data = [UInt8](repeating: 0, count: source.width * source.height * 4)
        let context = try #require(CGContext(
            data: &data, width: source.width, height: source.height, bitsPerComponent: 8, bytesPerRow: source.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        self.data = data
    }

    func count(_ color: Color) -> Int { matches(color).count }

    /// The box around the pixels in `color`, in points.
    func bounds(_ color: Color) -> CGRect? {
        let found = matches(color)
        let xs = found.map { $0 % width }, ys = found.map { $0 / width }
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            .applying(CGAffineTransform(scaleX: 1 / image.scale, y: 1 / image.scale))
    }

    private func matches(_ color: Color) -> [Int] {
        let resolved = color.resolve(in: EnvironmentValues())
        let target = [resolved.red, resolved.green, resolved.blue].map { Int(($0 * 255).rounded()) }
        return (0..<data.count / 4).filter { pixel in
            data[pixel * 4 + 3] == 255 && (0..<3).allSatisfy { abs(Int(data[pixel * 4 + $0]) - target[$0]) <= 3 }
        }
    }
}
