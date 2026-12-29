import ComposeFeature
import GRDB
import MailFeature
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

/// Which of its pictures an avatar shows, and when it changes on screen: a contact's photo (decision 0108), then the logo
/// the company publishes (decision 0135), then the domain's icon (decision 0106), then initials.
@MainActor
@Suite(.timeLimit(.minutes(1)))
final class AvatarSourcesTests {
    private static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    private static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    private static let sam = EmailAddress(name: "Sam Tester", address: "sam@example.net")
    /// At the one company the app's list of shared mailboxes has a domain below: `privaterelay.appleid.com`. No site is
    /// asked, as in every test here.
    private static let apple = EmailAddress(name: "Company News", address: "news@appleid.com")
    private static let icon = TestIcon.color
    private static let green = Color(hex: 0x00C800)
    /// The sky in Bruno's picture, which fills most of it.
    private static let sky = Color(hex: 0x00C8E6)

    private let folder = FileManager.default.temporaryDirectory.appending(path: "AvatarSources-\(UUID().uuidString)")
    private static let logo = TestLogo.color
    private let sites = RecordingSites { url in
        .image(url.path() == "/logo.svg" ? TestLogo.square : TestIcon.png(180, 180))
    }

    private struct Records: CompanyLogoRecords {
        func logoURL(for mainDomain: String) async throws -> URL? { URL(string: "https://\(mainDomain)/logo.svg") }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    // MARK: Changes

    /// In a row that stays on screen: the photo replaces the icon once it is found. Contacts having none any more gives
    /// back the icon, or the initials where the message didn't pass, and so does access being taken away.
    @Test(arguments: [DMARCVerdict.pass, .notPass, .unknown])
    func aPhotoReplacesWhatWasThereAndGivesItBack(verdict: DMARCVerdict) async throws {
        let icons = try await iconsOnDisk()
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let initials = DrawnInitials(sender: Self.ada).color
        let screen = try Screen(
            InboxRow(thread: thread(from: Self.ada, verdict)).padding(40)
                .environment(\.contactPhotos, photos).environment(\.domainIcons, icons),
            colors: ["icon": Self.icon, "initials": initials, "photo": Self.green])
        defer { screen.close() }
        let without = verdict == .pass ? Self.icon : initials
        let every = [Self.icon, initials, Self.green]
        func expect(_ color: Color, _ when: String) async throws {
            let image = try await screen.shot(when) { image in image.count(color) > 500 }
            for other in every where other != color { #expect(image.count(other) == 0, "\(when): \(screen.seen(image))") }
        }

        try await contacts.waitForReads(1)
        try await expect(without, "While the photo is looked up")
        contacts.answer(try Self.picture)
        try await expect(Self.green, "Once the photo is found")

        photos.drop()
        try await contacts.waitForReads(2)
        contacts.answer(nil)
        try await expect(without, "Once the contact has no photo")

        photos.drop()
        try await contacts.waitForReads(3)
        contacts.answer(try Self.picture)
        try await expect(Self.green, "Once the photo is back")
        contacts.setAccess(.denied)
        photos.checkAccess()
        try await expect(without, "Once access is gone")
    }

    /// In a real thread of two messages from one address, of which one passed: both show the photo, then the icon and
    /// the initials come back, each beside its own message. The site is asked once, photo or not.
    @Test func aThreadsMessagesShowThePhotoAndThenTheirOwnPictures() async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [message("m1", from: Self.ada, .pass), message("m2", from: Self.ada, .notPass)]))
        let icons = icons(store)
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let looked = Task { try await avatarOnScreen(Self.ada, photos: photos) { $0.count(Self.green) > 500 } }
        try await contacts.waitForReads(1)
        contacts.answer(try Self.picture)
        #expect(try await looked.value.count(Self.green) > 500)

        let model = openThread("t", in: store, domainIcons: icons)
        let initials = DrawnInitials(sender: Self.ada).color
        let screen = try Screen(
            NavigationStack { ThreadView(model: model) }.environment(\.scenePhase, .active)
                .environment(\.contactPhotos, photos).environment(\.domainIcons, icons),
            colors: ["icon": Self.icon, "initials": initials, "photo": Self.green])
        defer { screen.close() }

        try await waitForPictures(1, in: store)
        let photo = try await screen.shot("The photo beside both messages") { $0.count(Self.green) > 1_500 }
        #expect(photo.count(Self.icon) == 0 && photo.count(initials) == 0, "\(screen.seen(photo))")

        photos.drop()
        try await contacts.waitForReads(2)
        contacts.answer(nil)
        let after = try await screen.shot("The icon and the initials once the photo is gone") {
            $0.count(Self.icon) > 500 && $0.count(initials) > 500
        }
        Attachment.record(try #require(after.image.pngData()), named: "thread-after-the-photo.png")
        #expect(after.count(Self.green) == 0, "The photo stayed")
        let passed = try #require(after.bounds(Self.icon), "No icon beside the message that passed")
        let failed = try #require(after.bounds(initials), "No initials beside the message that didn't")
        #expect(passed.maxY <= failed.minY, "The icon \(passed) isn't beside the first message, above \(failed)")
        #expect(sites.urls == ["https://example.com/apple-touch-icon.png"])
    }

    // MARK: The company's logo

    /// A row on screen, its company's icon on the phone. The logo takes the icon's place as it lands, a photo takes the
    /// logo's, and it comes back when the photo goes. It fills the circle and is cropped to it.
    @Test func theLogoComesBeforeTheIconAndAfterThePhoto() async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [message("m", from: Self.ada, .pass)]))
        try await open(store, icons(store), finds: 1)
        let icons = icons(store, records: Records())
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let initials = DrawnInitials(sender: Self.ada).color
        let screen = try Screen(
            InboxRow(thread: thread(from: Self.ada, .pass)).padding(40)
                .environment(\.contactPhotos, photos).environment(\.domainIcons, icons),
            colors: ["logo": Self.logo, "icon": Self.icon, "initials": initials, "photo": Self.green])
        defer { screen.close() }
        let every = [Self.logo, Self.icon, Self.green, initials]
        func expect(_ color: Color, _ when: String) async throws -> Pixels {
            let image = try await screen.shot(when) { $0.count(color) > 500 }
            for other in every where other != color { #expect(image.count(other) == 0, "\(when): \(screen.seen(image))") }
            return image
        }
        try await contacts.waitForReads(1)
        _ = try await expect(Self.icon, "Before the logo")
        contacts.answer(nil)

        try await open(store, icons, finds: 2)
        let shown = try await expect(Self.logo, "Once the logo landed")
        Attachment.record(try #require(shown.image.pngData()), named: "row-company-logo.png")
        // A square of 40 points has 1,600, and a circle in it 1,257, less the thin edge.
        let circle = try #require(shown.bounds(Self.logo)), count = shown.count(Self.logo)
        #expect((37...40).contains(circle.width) && (37...40).contains(circle.height), "\(circle)")
        #expect((1_050...1_260).contains(count), "\(count) pixels aren't a full circle's")

        // A second read here would take the answer meant for the one after the drop.
        #expect(contacts.reads == 1, "The avatar looked its photo up twice")
        photos.drop()
        try await contacts.waitForReads(2)
        contacts.answer(try Self.picture)
        _ = try await expect(Self.green, "Once the photo is found")
        photos.drop()
        try await contacts.waitForReads(3)
        contacts.answer(nil)
        _ = try await expect(Self.logo, "Once the photo is gone")
        #expect(sites.urls == ["https://example.com/apple-touch-icon.png", "https://example.com/logo.svg"])
    }

    /// Rows below a company whose logo is on the phone, as `aSenderNeverOpenedShowsItsMainDomainsIcon` has them.
    @Test(arguments: [
        ("cleo@appleid.com", DMARCVerdict.pass, true), ("cleo@mail.appleid.com", .pass, true),
        ("cleo@appleid.com", .notPass, false), ("cleo@appleid.com", .unknown, false),
        ("cleo@privaterelay.appleid.com", .pass, false), ("cleo@a.privaterelay.appleid.com", .pass, false),
        ("cleo@example.net", .pass, false),
    ])
    func onlyVerifiedMailFromTheCompanyShowsItsLogo(address: String, verdict: DMARCVerdict, showsLogo: Bool) async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [message("m", from: Self.apple, .pass)]))
        let icons = icons(store, records: Records())
        try await open(store, icons, finds: 1)
        let cleo = EmailAddress(name: "Cleo Marsh", address: address)
        let initials = DrawnInitials(sender: cleo).color
        let screen = try Screen(
            InboxRow(thread: thread(from: cleo, verdict)).padding(40).environment(\.domainIcons, icons),
            colors: ["logo": Self.logo, "initials": initials])
        defer { screen.close() }
        var row = try await screen.shot(showsLogo ? "The logo" : "The initials") {
            $0.count(showsLogo ? Self.logo : initials) > 500
        }
        if !showsLogo {
            // As in `aSenderNeverOpenedShowsItsMainDomainsIcon`.
            try await Task.sleep(for: .milliseconds(500))
            row = try screen.draw()
        }
        #expect((row.count(Self.logo) > 500) == showsLogo, "\(screen.seen(row))")
        #expect((row.count(initials) > 500) == !showsLogo, "\(screen.seen(row))")
        #expect(sites.urls == ["https://appleid.com/logo.svg"], "The row asked a site")
    }

    // MARK: The main domain's icon

    /// Rows on screen from senders whose mail was never opened, below a company whose icon is on the phone. A verified one
    /// comes to show it by its own lookup. No other verdict does, nor does a shared mailbox's domain below the company's.
    /// No site is asked (decision 0131).
    @Test(arguments: [
        ("cleo@mail.appleid.com", DMARCVerdict.pass, true),
        ("cleo@mail.appleid.com", .notPass, false), ("cleo@mail.appleid.com", .unknown, false),
        ("cleo@privaterelay.appleid.com", .pass, false), ("cleo@a.privaterelay.appleid.com", .pass, false),
    ])
    func aSenderNeverOpenedShowsItsMainDomainsIcon(
        address: String, verdict: DMARCVerdict, showsIcon: Bool
    ) async throws {
        let icons = try await iconsOnDisk(of: Self.apple)
        let cleo = EmailAddress(name: "Cleo Marsh", address: address)
        let initials = DrawnInitials(sender: cleo).color
        let screen = try Screen(
            InboxRow(thread: thread(from: cleo, verdict)).padding(40).environment(\.domainIcons, icons),
            colors: ["icon": Self.icon, "initials": initials])
        defer { screen.close() }
        var row = try await screen.shot(showsIcon ? "The icon" : "The initials") {
            $0.count(showsIcon ? Self.icon : initials) > 500
        }
        if !showsIcon {
            // From the row's first drawing, an icon that shouldn't come has half a second to. A lookup takes far less.
            try await Task.sleep(for: .milliseconds(500))
            row = try screen.draw()
        }
        #expect((row.count(Self.icon) > 500) == showsIcon, "\(screen.seen(row))")
        #expect((row.count(initials) > 500) == !showsIcon, "\(screen.seen(row))")
        #expect(sites.urls == ["https://appleid.com/apple-touch-icon.png"], "The row asked a site")
    }

    /// Kyle signs out with the inbox on screen while Contacts and a company's site are both still to answer: neither
    /// answer is kept, and no avatar looks again.
    @Test func signingOutWithBothLookupsOutKeepsNeitherAnswer() async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [message("m1", from: Self.ada, .pass)], historyID: "100"))
        let (gate, release) = AsyncStream<Void>.makeStream()
        let answered = Mutex(false)
        let sites = RecordingSites { _ in
            // Ignores its cancellation, as an answer already on its way would.
            await Task { for await _ in gate { break } }.value
            answered.withLock { $0 = true }
            return .image(TestIcon.png(180, 180))
        }
        let icons = DomainIcons(store: store, fetcher: DomainIconFetcher(transport: sites),
                                folder: folder, isOnline: { true })
        let contacts = HeldContacts()
        let mail = MailModel(
            store: store, syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(), sender: FakeMailSender(),
            drafts: .temporary(), contacts: contacts, domainIcons: icons)
        let auth = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:],
            onSignOut: { try await mail.eraseAll() })
        await auth.start()
        let root = RootView(auth: auth, mail: mail, composeOpener: ComposeOpener(mail: mail))
        let screen = try Screen(root.installsMailRedaction())
        defer { screen.close() }
        try await contacts.waitForReads(1)
        icons.opened(try store.recordOpenedDomains(messageIDs: ["m1"], at: .now) { _ in false })
        try await wait("the site to be asked") { !sites.requests.isEmpty }
        #expect(sites.requests.count == 1)
        let reads = contacts.reads

        await auth.signOut()
        contacts.answer(try Self.picture)
        release.yield()
        try await wait("the site's answer") { answered.withLock { $0 } }
        // Long enough for an answer that is kept after all to have been.
        try await Task.sleep(for: .milliseconds(200))

        #expect(!auth.isSignedIn)
        // An avatar's first frame, drawn before any lookup, has only what is in memory.
        let kept = ImageRenderer(content: AvatarView(sender: Self.ada, verdict: .pass).frame(width: 40, height: 40)
            .environment(\.contactPhotos, mail.contactPhotos).environment(\.domainIcons, icons))
        let first = try Pixels(try #require(kept.uiImage))
        #expect(first.count(Self.green) == 0, "The photo was kept")
        #expect(first.count(Self.icon) == 0 && first.count(DrawnInitials(sender: Self.ada).color) > 500, "The icon was kept")
        #expect(try store.picturesFound() == 0, "The icon's answer was kept")
        #expect(!FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)), "The icon's file was kept")
        #expect(contacts.reads == reads, "An avatar looked again")
        #expect(sites.requests.count == 1)
    }

    // MARK: Many at once

    /// The inbox's lookups run three at a time, so several companies' pictures can land in one frame. SwiftUI starts a view's
    /// `.task(id:)` again for only the first few changes of the id in a frame, so an avatar that relied on that kept its
    /// initials though its icon was on the phone.
    @Test func everyAvatarShowsAPictureThatLandsWithOthers() async throws {
        let store = try MailStore.inMemory()
        try store.replaceSendAs([SendAsAddress(address: "sam@own.example", isPrimary: true, isDefault: true)])
        let senders = (0..<15).map { EmailAddress(address: "news@firm\($0).example") }
        try store.apply(SyncBatch(messages: senders.map { sender in
            Message(
                id: sender.address, threadID: sender.address, internalDate: Date(timeIntervalSince1970: 1_797_000_000),
                labelIDs: [PillarStore.Label.inboxID], snippet: "", headers: MessageHeaders(subject: "Sale", from: sender),
                dmarcVerdict: .pass)
        }))
        let icons = icons(store)
        let screen = try Screen(
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(44)), count: 5)) {
                ForEach(senders, id: \.address) { AvatarView(sender: $0, verdict: .pass) }
            }.environment(\.domainIcons, icons),
            colors: ["icon": Self.icon])
        defer { screen.close() }
        #expect(try screen.draw().count(Self.icon) == 0)
        icons.isActive = true
        icons.inboxChanged()
        try await wait("the lookups") { sites.requests.count == senders.count && Self.isIdle(icons) }
        // An icon covers most of its circle's 1,257 square points.
        _ = try await screen.shot("Every sender's icon") { $0.count(Self.icon) > senders.count * 1_100 }

        // Sign-out, with all of them on screen.
        try store.eraseAll()
        try await icons.removeAll()
        _ = try await screen.shot("No icon after the sign-out") { $0.count(Self.icon) == 0 }
    }

    /// Contacts changes again while the photos are still looked up, more than once in a frame. SwiftUI starts a view's
    /// `.task(id:)` again for only the first few changes of the id in a frame (three, on iOS 27.0), whatever changes it, so an
    /// avatar that relied on that lost its photo: after four changes of Contacts, or after two in a frame in which its row had shown another sender.
    /// Each round ends with a photo for every avatar, or with none.
    @Test(arguments: [(senders: 0, contacts: 2), (senders: 0, contacts: 4), (senders: 2, contacts: 2)])
    func everyAvatarFollowsContactsThatChangeSeveralTimesInAFrame(changes: (senders: Int, contacts: Int)) async throws {
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts), grid = Grid()
        let screen = try Screen(GridOfAvatars(grid: grid).environment(\.contactPhotos, photos), colors: ["photo": Self.green])
        defer { screen.close() }
        defer { contacts.answer(nil) }
        try await contacts.waitForReads(Grid.count)
        let picture = try Self.picture
        // Long enough for SwiftUI to take the change and the lookups to start, and well within a frame.
        func turn() async { for _ in 0..<30 { await Task.yield() } }

        // A round's changes can fall into two frames and lose nothing, so there are ten.
        for round in 0..<10 {
            for change in 0..<changes.senders {
                grid.host = change.isMultiple(of: 2) ? "example.net" : "example.com"
                await turn()
            }
            for _ in 0..<changes.contacts {
                photos.drop()
                await turn()
            }
            let hasPhoto = round.isMultiple(of: 2)
            _ = try await screen.shot("Round \(round), \(hasPhoto ? "every" : "no") photo") {
                contacts.answer(hasPhoto ? picture : nil)
                let photo = $0.count(Self.green)
                return hasPhoto ? photo > Grid.count * 1_100 : photo == 0
            }
        }
    }

    /// Avatars draw a picture from memory that goes before their first look, as Contacts changes or Kyle signs out. Each has
    /// one source, since a picture landing from the other would draw it again.
    @Test(arguments: [true, false]) func aPictureThatGoesBeforeTheFirstLookDoesNotStay(isPhoto: Bool) async throws {
        let icons = try await iconsOnDisk(), contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let color = isPhoto ? Self.green : Self.icon, picture = try Self.picture
        let avatars = GridOfAvatars(grid: Grid())
            .environment(\.contactPhotos, isPhoto ? photos : nil).environment(\.domainIcons, isPhoto ? nil : icons)
        let before = try Screen(avatars)
        _ = try await before.shot("Every picture") { contacts.answer(picture); return $0.count(color) > Grid.count * 1_100 }
        before.close()
        // Holds the main thread until the files are gone, so that the rest of the sign-out comes before the looks.
        let signOut = isPhoto ? nil : Task { try await icons.removeAll() }
        await Task.yield()
        let deadline = ContinuousClock.now + .seconds(30)
        while !isPhoto, FileManager.default.fileExists(atPath: folder.path), ContinuousClock.now < deadline { usleep(1_000) }
        let screen = try Screen(avatars, colors: ["picture": color])
        defer { screen.close() }
        #expect(try screen.draw().count(color) > Grid.count * 1_100, "Not drawn from memory")
        if isPhoto { photos.drop() }
        try await signOut?.value
        _ = try await screen.shot("No picture") { contacts.answer(nil); return $0.count(color) == 0 }
    }

    /// 300 avatars come and go, 15 at a time, while neither Contacts nor a company's picture changes. Only those on screen
    /// wait to be told of the next change, and once the screen has gone, none does.
    @Test func anAvatarThatGoesNoLongerWaitsForChanges() async throws {
        let icons = try await iconsOnDisk()
        let photos = ContactPhotos(contacts: FakeContacts(access: .allowed)), grid = Grid()
        /// How many wait for `icons`, and for `photos`.
        func waiting() throws -> [Int] {
            try [Mirror(reflecting: icons), Mirror(reflecting: photos)].map { source in
                let changes = try #require(source.descendant("changes"))
                let avatars = Mirror(reflecting: changes).descendant("avatars") as? [UUID: AsyncStream<Void>.Continuation]
                return try #require(avatars).count
            }
        }
        #expect(try waiting() == [0, 0])
        let screen = try Screen(
            GridOfAvatars(grid: grid).environment(\.contactPhotos, photos).environment(\.domainIcons, icons))
        defer { screen.close() }
        for round in 0..<20 {
            grid.first = round * Grid.count
            _ = try screen.draw()
            try await wait("round \(round)'s avatars alone", seen: { "Waiting: \((try? waiting()) ?? [])" }) {
                (try? waiting()) == [Grid.count, Grid.count]
            }
        }
        screen.close()
        try await wait("every avatar to go", seen: { "Waiting: \((try? waiting()) ?? [])" }) { (try? waiting()) == [0, 0] }
    }

    private static func isIdle(_ icons: DomainIcons) -> Bool {
        (Mirror(reflecting: icons).descendant("inboxLookups") as? [String: Task<Void, Never>])?.isEmpty == true
    }

    // MARK: Reuse

    /// One row comes to show other senders while pictures are shown or on their way. In no frame does a sender have a
    /// picture of another's.
    @Test func aReusedRowNeverShowsAnothersPicture() async throws {
        let icons = try await iconsOnDisk()
        let contactPhoto = await FakeContacts(access: .allowed).photo(for: Self.bruno.address)
        let picture = try #require(contactPhoto)
        let contacts = HeldContacts(heldAddress: Self.bruno.address)
        let photos = ContactPhotos(contacts: contacts)
        let row = Shown(thread(from: Self.bruno, .notPass))
        let ada = DrawnInitials(sender: Self.ada).color, sam = DrawnInitials(sender: Self.sam).color
        let screen = try Screen(
            ReusedRow(shown: row).environment(\.contactPhotos, photos).environment(\.domainIcons, icons),
            colors: ["Bruno's photo": Self.sky, "icon": Self.icon, "Ada's initials": ada, "Sam's initials": sam])
        defer { screen.close() }
        defer { contacts.answer(nil) }
        try await contacts.waitForReads(1)

        /// Check every frame for half a second, and then until the expected picture comes or the time limit ends the test. The
        /// first frame with a wrong picture ends it too: a picture that stays would fail every later frame, each in CI's log.
        func watch(_ sender: EmailAddress, _ verdict: DMARCVerdict, ends: Color, never: [Color], _ when: String,
                   afterFirstFrame: (() async throws -> Void)? = nil) async throws {
            row.thread = thread(from: sender, verdict)
            var start = ContinuousClock.now
            var last = try screen.draw()
            var afterFirstFrame = afterFirstFrame
            while true {
                for color in never { try #require(last.count(color) == 0, "\(when): \(screen.seen(last))") }
                if let action = afterFirstFrame {
                    afterFirstFrame = nil
                    try await action()
                    start = .now
                }
                if ContinuousClock.now - start >= .milliseconds(500), last.count(ends) > 500 { return }
                try await screen.pause(.milliseconds(20), waitingFor: when, last: last)
                last = try screen.draw()
            }
        }

        // Bruno's lookup answers while the row shows Sam.
        try await watch(Self.sam, .pass, ends: sam, never: [Self.sky, Self.icon], "From Bruno's lookup to Sam") {
            try await contacts.waitForCancellation()
            contacts.answer(picture)
        }

        func answerSlowly() async throws {
            try await contacts.waitForReads(2)
            // The old half-second deadline expired before a lookup this slow could answer.
            try await Task.sleep(for: .milliseconds(750))
            contacts.answer(picture)
        }
        async let slowAnswer: Void = answerSlowly()
        try await watch(Self.bruno, .notPass, ends: Self.sky, never: [Self.icon, sam], "To Bruno")
        try await slowAnswer
        try await watch(Self.ada, .pass, ends: Self.icon, never: [Self.sky], "From Bruno's photo to Ada")
        try await watch(Self.sam, .pass, ends: sam, never: [Self.sky, Self.icon], "From Ada's icon to Sam")
        try await watch(Self.ada, .pass, ends: Self.icon, never: [Self.sky, sam], "Back to Ada")
        try await watch(Self.ada, .notPass, ends: ada, never: [Self.sky, Self.icon], "To Ada's mail that didn't pass")
        try await watch(Self.bruno, .pass, ends: Self.sky, never: [ada, sam], "To Bruno's mail that passed")
    }

    // MARK: Helpers

    private static var picture: Data {
        get throws {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width: 120, height: 120), format: format).pngData { context in
                UIColor(green).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
            }
        }
    }

    private func icons(_ store: MailStore, records: Records? = nil) -> DomainIcons {
        DomainIcons(store: store, fetcher: DomainIconFetcher(transport: sites), logoRecords: records, folder: folder,
                    isOnline: { true })
    }

    /// The icon of `sender`'s company is on disk, as after an open of its mail.
    private func iconsOnDisk(of sender: EmailAddress = ada) async throws -> DomainIcons {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [message("m", from: sender, .pass)]))
        let icons = icons(store)
        try await open(store, icons, finds: 1)
        return icons
    }

    /// Opens the message `m`, and waits until the store has found `count` pictures in all.
    private func open(_ store: MailStore, _ icons: DomainIcons, finds count: Int) async throws {
        icons.opened(try store.recordOpenedDomains(messageIDs: ["m"], at: .now) { _ in false })
        try await waitForPictures(count, in: store)
    }

    /// A picture's decode runs at a low priority, so a busy machine can hold it up for seconds.
    private func waitForPictures(_ count: Int, in store: MailStore) async throws {
        try await wait("picture \(count) to land on disk", seen: { "Sites asked: \(sites.urls)" }) {
            (try? store.picturesFound()) == count
        }
    }

    private func message(_ id: String, from sender: EmailAddress, _ verdict: DMARCVerdict) -> Message {
        Message(
            id: id, threadID: "t", internalDate: Date(timeIntervalSince1970: id == "m2" ? 1_797_000_060 : 1_797_000_000),
            labelIDs: [PillarStore.Label.inboxID], snippet: "",
            headers: MessageHeaders(subject: "Lunch", from: sender, to: [Self.sam]), dmarcVerdict: verdict)
    }

    private func thread(from sender: EmailAddress, _ verdict: DMARCVerdict) -> InboxThread {
        var thread = InboxThread(
            id: "t", subject: "Lunch on Friday", snippet: "Hi", senderNames: [sender.name],
            lastMessageDate: Date(timeIntervalSince1970: 1_797_000_000), messageCount: 1, isUnread: true,
            avatarSender: sender)
        thread.avatarVerdict = verdict
        return thread
    }
}

/// Decision 0135 on the fake-data mode's Gmail, sites and logo records. In `MailModelTests`, which runs alone, since this
/// switches the fake's one mode for the whole process.
extension MailModelTests {
    /// The app as it opens on a new inbox (decision 0157): the row of a verified company at a subdomain comes to show the
    /// icon its main domain gave, while the inbox is on screen, with no thread opened. Only the two companies' main domains
    /// are asked. Behind another app nothing is asked, until it is in use.
    ///
    /// The same for an icon that only the company's home page names (decision 0161).
    @Test(arguments: [false, true])
    func aRowShowsItsCompanysIconWithNothingOpened(isNamedByPage: Bool) async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "NothingOpened-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sites = RecordingSites { url in
            switch url.absoluteString {
            case "https://fernway.example/apple-touch-icon.png" where !isNamedByPage: .image(TestIcon.png(180, 180))
            case "https://fernway.example/": .page("<head><link rel=icon type=image/png href=//fernway.example/files/a.png></head>")
            case "https://fernway.example/files/a.png": .image(TestIcon.png(180, 180))
            default: .missing
            }
        }
        let mail = AppEnvironment.mail(
            storeURL: folder.appending(path: "Mail.sqlite"),
            client: GmailClient(
                tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.avatars)),
            accountID: { "sam" },
            attachmentsFolder: folder.appending(path: "Attachments"), draftURL: folder.appending(path: "Draft.json"),
            iconFetcher: DomainIconFetcher(transport: sites), isOnline: { true })
        let auth = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:], onSignOut: {})
        await auth.start()
        let phase = Phase()
        let screen = try Screen(PhasedRoot(phase: phase, auth: auth, mail: mail, composeOpener: ComposeOpener(mail: mail)), colors: ["icon": TestIcon.color])
        defer { screen.close() }

        try await wait("the first sync") { mail.threads.count == 9 && (try? mail.store.hasSynced()) == true }
        try await Task.sleep(for: .milliseconds(500))
        #expect(sites.urls.isEmpty, "Asked with the app not in use")
        #expect(try screen.draw().count(TestIcon.color) == 0)

        phase.value = .active
        // Two rows, of its two subdomains.
        let inbox = try await screen.shot("The icon in both rows") { $0.count(TestIcon.color) > 1_500 }
        Attachment.record(
            try #require(inbox.image.pngData()), named: "inbox-nothing-opened\(isNamedByPage ? "-named-by-page" : "").png")
        let asked = [
            "https://example.com/", "https://example.com/apple-touch-icon.png", "https://example.com/favicon.ico",
        ] + (isNamedByPage ? ["https://fernway.example/"] : []) + ["https://fernway.example/apple-touch-icon.png"]
            + (isNamedByPage ? ["https://fernway.example/favicon.ico", "https://fernway.example/files/a.png"] : [])
        try await wait("the other company's answer") { sites.requests.count >= asked.count }
        try await Task.sleep(for: .milliseconds(300))
        #expect(sites.urls.sorted() == asked)
        #expect(try await mail.store.reader.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM openedDomain") } == 0)
        try await mail.eraseAll()
    }

    /// A company that publishes a logo shows it once a sync has brought its verified mail, with nothing opened: in the
    /// inbox, in the thread and in a search. Mail that says it is from there and failed the check keeps its initials, opened
    /// or not, and asks for nothing.
    @Test func aCompanysPublishedLogoShows() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "CompanyLogo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // As `makeMail` calls it for the fake-data mode, but for the folder.
        let mail = AppEnvironment.mail(
            storeURL: folder.appending(path: "Mail.sqlite"),
            client: GmailClient(
                tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.companyLogo)),
            accountID: { "sam" },
            attachmentsFolder: folder.appending(path: "Attachments"), draftURL: folder.appending(path: "Draft.json"),
            iconFetcher: DomainIconFetcher(transport: FakeDomainIconTransport(arguments: [])), logoRecords: FakeCompanyLogos(),
            isOnline: { true })
        let opener = ComposeOpener(mail: mail)
        await mail.refresh()
        let asked = FakeDomainIconTransport.requests.count
        let auth = AuthModel(setup: .notConfigured(.missing(setting: AppConfig.Setting.clientID)),
                             secrets: InMemorySecretStore(), onSignOut: {})

        // The square behind the company's drawing, which reaches the circle's top and sides.
        let logo = Color(hex: 0x123C69)
        let company = DrawnInitials(sender: EmailAddress(name: "Tidewell Kettles", address: "hello@news.tidewell.example")).color
        let forger = DrawnInitials(sender: EmailAddress(name: "Tidewell Prizes", address: "prizes@tidewell.example")).color
        try #require(company != forger)
        // A failure names the colours counted in the last drawing, and whether the logo had reached the phone, so a
        // shot that never comes says whether the walk or the drawing was behind (run 52197472427 timed out in "thread").
        /// With `nothingMore`, for a check that nothing more is asked or shown: once `accept` takes a drawing, a fixed
        /// 100 ms, the old drawing interval, for the thread's open to start whatever it starts, which nothing reports
        /// when it starts nothing, then the signal that every lookup has ended, then the drawing (decision 0176).
        func shot(
            _ name: String, _ view: some View, nothingMore: Bool = false, until accept: (Pixels) -> Bool
        ) async throws -> Pixels {
            let screen = try Screen(view.environment(\.scenePhase, .active),
                                    colors: ["logo": logo, "company": company, "forger": forger])
            defer { screen.close() }
            var pixels: Pixels
            do {
                pixels = try await screen.shot(name, until: accept)
                if nothingMore, let icons = mail.domainIcons {
                    try await Task.sleep(for: .milliseconds(100))
                    try await waitUntilIdle(icons)
                    pixels = try screen.draw()
                }
            } catch {
                let kept = (try? mail.store.hasLogo(mainDomain: "tidewell.example")) == true
                Issue.record("While waiting for \(name), the logo \(kept ? "was" : "wasn't") on the phone")
                throw error
            }
            Attachment.record(try #require(pixels.image.pngData()), named: "company-logo-\(name).png")
            return pixels
        }
        func thread(_ id: String) -> some View {
            NavigationStack { ThreadView(model: mail.thread(for: ThreadRoute(threadID: id))) }
                .environment(\.domainIcons, mail.domainIcons)
        }
        /// The logo once, as wide as an avatar.
        func expectOneLogo(_ pixels: Pixels, _ place: Comment) throws {
            let found = pixels.bounds(logo)
            let box = try #require(found, place)
            #expect((37...40).contains(box.width) && box.height <= 40, "\(place): \(box)")
        }

        let before = try await shot("before", MainView(auth: auth, mail: mail, composeOpener: opener)) { $0.count(company) > 500 && $0.count(forger) > 500 }
        #expect(before.count(logo) == 0 && before.count(company) > 500 && before.count(forger) > 500)

        let forged = try await shot("forged", thread("t-tidewell-forged"), nothingMore: true) { $0.count(forger) > 500 }
        #expect(forged.count(logo) == 0 && forged.count(forger) > 500)
        #expect(!FakeDomainIconTransport.requests.dropFirst(asked).contains { $0.contains("tidewell") }, "The forged mail asked for the logo")

        // As `RootView` says once the app is in use. The first sync's lookups have waited for it.
        mail.domainIcons?.isActive = true
        let inbox = try await shot("inbox", MainView(auth: auth, mail: mail, composeOpener: opener)) { $0.count(logo) > 300 && $0.count(forger) > 500 }
        try expectOneLogo(inbox, "The inbox")
        // Other senders in the inbox can have the colour of its initials too.
        #expect(inbox.count(company) <= before.count(company) - 500, "The row still shows its initials")
        #expect(inbox.count(forger) > 500, "The forged mail's row lost its initials")
        #expect(FakeDomainIconTransport.requests.dropFirst(asked).filter { $0.contains("tidewell") }
            == ["https://files.example.com/tidewell/logo.svg"])
        try expectOneLogo(await shot("thread", thread("t-tidewell")) { $0.count(logo) > 300 }, "The thread")
        let again = try await shot("forged-again", thread("t-tidewell-forged"), nothingMore: true) {
            $0.count(forger) > 500
        }
        #expect(again.count(logo) == 0 && again.count(forger) > 500)

        mail.search.text = "copper"
        let search = try await shot("search", MainView(auth: auth, mail: mail, composeOpener: opener)) { $0.count(logo) > 300 && $0.count(forger) == 0 }
        try expectOneLogo(search, "The search")
        #expect(search.count(forger) == 0, "The search shows the inbox")
    }
}

/// Whether the app is in use, for a test to change.
@Observable @MainActor
private final class Phase {
    var value = ScenePhase.background
}

private struct PhasedRoot: View {
    let phase: Phase
    let auth: AuthModel
    let mail: MailModel
    let composeOpener: ComposeOpener

    var body: some View {
        RootView(auth: auth, mail: mail, composeOpener: composeOpener)
            .environment(\.scenePhase, phase.value)
            .installsMailRedaction()
    }
}

/// The thread a row shows, for a test to change.
@Observable @MainActor
private final class Shown {
    var thread: InboxThread

    init(_ thread: InboxThread) { self.thread = thread }
}

private struct ReusedRow: View {
    let shown: Shown

    var body: some View { InboxRow(thread: shown.thread).padding(40) }
}

/// Which senders `GridOfAvatars` shows. A new `first` brings new avatars, a new `host` other senders to the same ones.
@Observable @MainActor
private final class Grid {
    static let count = 15
    var first = 0
    var host = "example.com"
}

private struct GridOfAvatars: View {
    let grid: Grid

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(44)), count: 5)) {
            ForEach(grid.first..<grid.first + Grid.count, id: \.self) {
                AvatarView(sender: EmailAddress(address: "person\($0)@\(grid.host)"), verdict: .pass)
            }
        }
    }
}

/// A view in a window of the app's.
@MainActor
private final class Screen {
    private let window: UIWindow
    private let colors: KeyValuePairs<String, Color>

    /// `colors` are the ones a failure counts in the drawing it saw.
    init(_ view: some View, colors: KeyValuePairs<String, Color> = [:]) throws {
        self.colors = colors
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }

    /// Draws until `accept` takes the drawing, and returns it. Only the test's time limit ends it otherwise. A check that
    /// something doesn't show or isn't asked waits for its own signal after this (decision 0176): the drawings come every
    /// 20 ms, where they came every 100 ms.
    func shot(_ what: String, until accept: (Pixels) -> Bool) async throws -> Pixels {
        while true {
            let pixels = try draw()
            if accept(pixels) { return pixels }
            try await pause(.milliseconds(20), waitingFor: what, last: pixels)
        }
    }

    /// Sleeps before the next drawing. If the time limit cancels the test, fails it with what the last one showed.
    func pause(_ duration: Duration, waitingFor what: String, last: Pixels) async throws {
        do {
            try await Task.sleep(for: duration)
        } catch {
            Issue.record("Never drawn: \(what). Last drawing: \(seen(last))")
            throw error
        }
    }

    /// How many pixels of each of `colors` a drawing has.
    func seen(_ pixels: Pixels) -> String {
        colors.map { name, color in "\(name) \(pixels.count(color)) px" }.joined(separator: ", ")
    }

    func draw() throws -> Pixels {
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        return try Pixels(UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        })
    }
}
