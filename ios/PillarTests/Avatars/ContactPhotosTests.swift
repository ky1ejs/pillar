import PillarAuth
import PillarAvatars
import PillarContacts
import PillarStore
import PillarSync
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import Pillar

/// The iPhone contacts' photos in the avatars (decision 0108), with `FakeContacts`' made-up people: Bruno has a photo,
/// Ada is a contact without one, and Sam is no contact.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ContactPhotosTests {
    private static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    private static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    private static let sam = EmailAddress(name: "Sam Tester", address: "sam@example.com")
    /// The sky in Bruno's picture, which fills most of it.
    private static let sky = Color(hex: 0x00C8E6)

    /// The same in the main view, with both of them in the inbox: the avatars on screen follow once the app is active.
    @Test func theInboxFollowsAChangeOfTheLimitedContactsOnceTheAppIsActive() async throws {
        let contacts = FakeContacts(access: .limited, people: [Self.brunoWithPhoto])
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(
            messages: [Self.ada, Self.bruno].map { sender in
                Message(
                    id: "m-\(sender.address)", threadID: "t-\(sender.address)",
                    internalDate: Date(timeIntervalSince1970: 1_797_000_000), labelIDs: [Label.inboxID], snippet: "Hi",
                    headers: MessageHeaders(subject: "Lunch", from: sender, to: [Self.sam], cc: []))
            }, historyID: "100"))
        let mail = MailModel(
            store: store, syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(), sender: FakeMailSender(),
            drafts: .temporary(), contacts: contacts)
        let auth = AuthModel(
            setup: .notConfigured(.missing(setting: AppConfig.Setting.clientID)), secrets: InMemorySecretStore(),
            onSignOut: {})
        let phase = Phase()
        let opener = ComposeOpener(mail: mail)
        let (window, close) = try show(PhasedView(phase: phase) { MainView(auth: auth, mail: mail, composeOpener: opener) })
        defer { close() }
        let ada = DrawnInitials(sender: Self.ada).color, bruno = DrawnInitials(sender: Self.bruno).color

        let before = try await shot(of: window) { $0.count(Self.sky) > 500 && $0.count(ada) > 500 }
        #expect(before.count(Self.sky) > 500 && before.count(ada) > 500, "Not Bruno's photo beside Ada's initials")

        phase.value = .background
        contacts.change(to: [Self.adaWithPhoto], notifying: false)
        try await settle()
        phase.value = .active
        let after = try await shot(of: window) { $0.count(bruno) > 500 && $0.count(ada) == 0 }
        #expect(after.count(bruno) > 500, "Bruno's photo stayed on screen")
        #expect(after.count(ada) == 0, "Ada's initials stayed on screen")
    }

    // MARK: Sign-out

    @Test func signingOutDropsTheKeptResults() async throws {
        let mail = MailModel(
            store: try MailStore.inMemory(), syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(),
            sender: FakeMailSender(), drafts: .temporary(), contacts: FakeContacts(access: .allowed))
        let photos = try #require(mail.contactPhotos)
        let shown = try await avatarOnScreen(Self.bruno, photos: photos) { $0.count(Self.sky) > 500 }
        #expect(shown.count(Self.sky) > 500, "No photo")
        // Its first frame, drawn before any lookup, has only what is in memory.
        let avatar = AvatarView(sender: Self.bruno)
        #expect(try pixels(of: avatar, photos, width: 40).count(Self.sky) > 500, "The photo wasn't kept")
        try await mail.eraseAll()
        #expect(try pixels(of: avatar, photos, width: 40).count(Self.sky) == 0, "The photo outlived the sign-out")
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
            #expect((row.count(DrawnInitials(sender: sender).color) > 1_000) != hasPhoto, "\(sender.name): wrong initials")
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
        #expect(thread.count(DrawnInitials(sender: Self.bruno).color) == 0, "Bruno's initials show beside his photo")
        for sender in [Self.ada, Self.sam] {
            #expect(thread.count(DrawnInitials(sender: sender).color) > 1_000, "No initials for \(sender.name)")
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
        let initials = try #require(without.bounds(DrawnInitials(sender: Self.bruno).color), "No initials at \(size)")
        let values = "\(size): photo \(photo), initials \(initials), row \(with.image.size) with it, \(without.image.size) without"
        #expect(with.image.size == without.image.size, "\(values)")
        for (a, b) in [(photo.minX, initials.minX), (photo.minY, initials.minY), (photo.maxX, initials.maxX), (photo.maxY, initials.maxY)] {
            #expect(abs(a - b) <= 1, "\(values)")
        }
    }

    // MARK: On screen

    /// A slow Contacts holds nothing up: the row is on screen with initials while the lookup is out, and changes to the
    /// photo when it answers. When access goes, so does the photo.
    @Test func aRowShowsInitialsUntilTheLookupReturns() async throws {
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let (window, close) = try show(
            InboxRow(thread: thread(from: Self.bruno)).padding(40).environment(\.contactPhotos, photos))
        defer { close() }
        let initials = DrawnInitials(sender: Self.bruno).color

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

    /// Contacts changes twice in a row, so the second look is out of date before it ends: the photo on screen stays until
    /// the third answers, and no initials flash up.
    @Test func aPhotoOnScreenStaysWhileItIsLookedUpAgain() async throws {
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let (window, close) = try show(
            InboxRow(thread: thread(from: Self.bruno)).padding(40).environment(\.contactPhotos, photos))
        defer { close() }
        let initials = DrawnInitials(sender: Self.bruno).color
        try await contacts.waitForReads(1)
        contacts.answer(Self.picture)
        #expect(try await shot(of: window) { $0.count(Self.green) > 500 }.count(Self.green) > 500, "The photo didn't show")

        photos.drop()
        try await contacts.waitForReads(2)
        photos.drop()
        contacts.answer(nil)
        // A busy main thread, so the second look's end is waiting when SwiftUI comes to cancel the avatar's task.
        usleep(50_000)
        try await contacts.waitForReads(3)
        try await settle()
        let again = try draw(window)
        #expect(contacts.isHolding)
        #expect(again.count(Self.green) > 500 && again.count(initials) == 0, "The initials flashed up")

        contacts.answer(nil)
        let gone = try await shot(of: window) { $0.count(initials) > 500 }
        #expect(gone.count(initials) > 500 && gone.count(Self.green) == 0, "The photo stayed after Contacts had none")
    }

    /// A row that goes takes its lookup with it.
    @Test func aRowThatGoesCancelsItsLookup() async throws {
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let (window, close) = try show(InboxRow(thread: thread(from: Self.bruno)).environment(\.contactPhotos, photos))
        defer { close() }
        try await contacts.waitForReads(1)
        window.rootViewController = nil
        try await wait("the lookup to be cancelled") { contacts.cancelled == 1 }
        contacts.answer(nil)
    }

    // MARK: Helpers

    private static let brunoWithPhoto = FakeContacts.Person(
        name: "Bruno Quill", addresses: ["bruno@example.com"], photo: "contact-photo-bruno")
    private static let adaWithPhoto = FakeContacts.Person(
        name: "Ada Fernsby", addresses: ["ada@example.com"], photo: "contact-photo-maya")

    /// Puts `view` on screen until the returned closure is called.
    private func show(_ view: some View) throws -> (UIWindow, close: () -> Void) {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        return (window, {
            window.isHidden = true
            window.rootViewController = nil
        })
    }

    /// Long enough for the tasks just started or cancelled to have run.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(100)) }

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
        for sender in [Self.ada, Self.bruno, Self.sam] {
            try await avatarOnScreen(sender, photos: photos, settling: .milliseconds(100)) {
                sender != Self.bruno || $0.count(Self.sky) > 500
            }
            #expect(contacts.photoReads.last == sender.address, "\(sender.name) wasn't looked up")
        }
        return photos
    }

    /// Shows Bruno's avatar until `picture` is on it, so it is in memory.
    private func answer(_ contacts: HeldContacts, _ photos: ContactPhotos, with picture: Data) async throws {
        let shown = Task { try await avatarOnScreen(Self.bruno, photos: photos) { $0.count(Self.green) > 500 } }
        try await contacts.waitForReads(1)
        contacts.answer(picture)
        try #require(try await shown.value.count(Self.green) > 500, "The photo didn't show")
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

/// The app's scene phase, for a test to change.
@Observable @MainActor
private final class Phase {
    var value = ScenePhase.active
}

private struct PhasedView<Content: View>: View {
    let phase: Phase
    @ViewBuilder let content: Content

    var body: some View { content.environment(\.scenePhase, phase.value) }
}
