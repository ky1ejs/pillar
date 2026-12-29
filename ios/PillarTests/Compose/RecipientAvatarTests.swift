import ComposeFeature
import GRDB
import MailFeature
import PillarAuth
import PillarAvatars
import PillarContacts
import PillarStore
import PillarSync
import PillarUI
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import Pillar

/// The avatars in compose's recipient suggestions (decision 0136): a contact's photo, or else the icon the phone holds
/// for the address's domain, or else initials, with nothing asked of any site. Made-up people and domains.
@MainActor
@Suite(.timeLimit(.minutes(1)))
final class RecipientAvatarTests {
    private static let bruno = RecipientSuggestion(name: "Bruno Quill", address: "bruno@example.com")
    /// At the domain of a company whose verified mail was opened, though none came from her.
    private static let bea = RecipientSuggestion(name: "Bea Thornton", address: "Bea@Fernway.example")
    private static let ada = RecipientSuggestion(name: "Ada Fernsby", address: "ada@example.com")
    /// The sky in Bruno's picture, which fills most of it.
    private static let sky = Color(hex: 0x00C8E6)
    private static let icon = TestIcon.color

    private let folder = FileManager.default.temporaryDirectory.appending(path: "RecipientAvatar-\(UUID().uuidString)")
    private let sites = RecordingSites { url in
        .image(url.path() == "/logo.svg" ? TestLogo.square : TestIcon.png(180, 180))
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    // MARK: Which picture

    /// Bruno is a contact with a photo and Ada one without. Bea's address has a held icon in another case. No message
    /// or verdict is involved.
    @Test func aRowShowsAPhotoOrAHeldIconOrInitials() async throws {
        let icons = try await iconsOnDisk(from: "news@fernway.example")
        let photos = ContactPhotos(contacts: FakeContacts(access: .allowed))
        for (person, color) in [(Self.bruno, Self.sky), (Self.bea, Self.icon), (Self.ada, Self.initials(Self.ada))] {
            let row = try await shown(person, photos: photos, icons: icons) { $0.count(color) > 500 }
            Attachment.record(try #require(row.image.pngData()), named: "suggestion-\(person.name).png")
            #expect(row.count(color) > 500, "\(person.name)")
            for other in [Self.sky, Self.icon, Self.initials(person)] where other != color {
                #expect(row.count(other) == 0, "\(person.name) shows a second picture")
            }
        }
    }

    /// A contact's photo comes before their company's icon, and the icon shows while Contacts can't be read, which the
    /// row never asks for.
    @Test func aPhotoComesBeforeTheIconAndContactsAreNeverAskedFor() async throws {
        let icons = try await iconsOnDisk(from: "news@fernway.example")
        let people = [FakeContacts.Person(name: "Bea Thornton", addresses: ["bea@fernway.example"], photo: "contact-photo-bruno")]
        let allowed = ContactPhotos(contacts: FakeContacts(access: .allowed, people: people))
        let photo = try await shown(Self.bea, photos: allowed, icons: icons) { $0.count(Self.sky) > 500 }
        #expect(photo.count(Self.sky) > 500 && photo.count(Self.icon) == 0)

        let contacts = FakeContacts(people: people)
        let without = try await shown(Self.bea, photos: ContactPhotos(contacts: contacts), icons: icons) {
            $0.count(Self.icon) > 500
        }
        #expect(without.count(Self.icon) > 500 && without.count(Self.sky) == 0)
        #expect(contacts.requests == 0 && contacts.photoReads.isEmpty)
    }

    /// A domain whose mail was never opened has no icon on the phone, nor has one that only looks like the company's.
    /// Opened, verified mail from a shared mailbox gives none either.
    @Test func aRecipientWithNoHeldIconOrAtASharedMailboxShowsInitials() async throws {
        let store = try MailStore.inMemory()
        let icons = icons(store)
        try await open(["news@fernway.example", "noor@example.gmail.com"], in: store, icons)
        for address in ["cleo@elsewhere.example", "cleo@fernvvay.example", "noor@example.gmail.com", "cleo", ""] {
            let person = RecipientSuggestion(name: "Cleo Marsh", address: address)
            let row = try await shown(person, photos: nil, icons: icons, settling: .milliseconds(300)) { _ in true }
            #expect(row.count(Self.initials(person)) > 500, "\(address) shows no initials")
            #expect(row.count(Self.icon) == 0, "\(address) shows an icon")
        }
    }

    /// Below a company whose icon is held (decision 0131), a recipient whose own domain's mail was never opened shows
    /// that icon. One at a shared mailbox's domain there, or below it, shows initials. Apple's is the one company the
    /// app's list has such a domain below. No site is asked, as in every test here.
    @Test func aRecipientBelowACompanyShowsItsIconUnlessAtASharedMailbox() async throws {
        let store = try MailStore.inMemory()
        let icons = icons(store)
        try await open(["news@appleid.com"], in: store, icons)
        for (address, showsIcon) in [
            ("cleo@studio.appleid.com", true), ("cleo@privaterelay.appleid.com", false),
            ("cleo@a.privaterelay.appleid.com", false),
        ] {
            let person = RecipientSuggestion(name: "Cleo Marsh", address: address)
            let row = try await shown(
                person, photos: nil, icons: icons, settling: showsIcon ? .zero : .milliseconds(500)
            ) { $0.count(showsIcon ? Self.icon : Self.initials(person)) > 500 }
            #expect((row.count(Self.icon) > 500) == showsIcon, "\(address)")
            #expect((row.count(Self.initials(person)) > 500) == !showsIcon, "\(address)")
        }
    }

    /// The logo the recipient's company publishes, once the phone holds it, comes before its website's icon, which it holds
    /// too, and after a contact's photo (decision 0135). Neither row asks a site or for a record.
    @Test func aHeldLogoComesBeforeTheIconAndAfterThePhoto() async throws {
        let store = try MailStore.inMemory(), records = Records()
        // The shipped list of top-level domains lacks `example`, so no logo is fetched from a host under it.
        let person = RecipientSuggestion(name: "Bea Thornton", address: "Bea@Example.com")
        // The icon was found before the app looked for logos.
        try await open(["news@example.com"], in: store, icons(store))
        let icons = icons(store, records: records)
        try store.apply(SyncBatch(messages: [message("later", from: "news@example.com")]))
        icons.opened(try store.recordOpenedDomains(messageIDs: ["later"], at: .now) { _ in false })
        try await wait("the logo, beside the icon") { (try? store.picturesFound()) == 2 }
        let asked = sites.urls
        #expect(records.asked == ["example.com"] && asked.last == "https://example.com/logo.svg")

        let row = try await shown(person, photos: nil, icons: icons) { $0.count(TestLogo.color) > 500 }
        Attachment.record(try #require(row.image.pngData()), named: "suggestion-company-logo.png")
        #expect(row.count(TestLogo.color) > 500 && row.count(Self.icon) == 0)

        let people = [FakeContacts.Person(name: "Bea Thornton", addresses: ["bea@example.com"], photo: "contact-photo-bruno")]
        let photos = ContactPhotos(contacts: FakeContacts(access: .allowed, people: people))
        let photo = try await shown(person, photos: photos, icons: icons) { $0.count(Self.sky) > 500 }
        #expect(photo.count(Self.sky) > 500 && photo.count(TestLogo.color) == 0 && photo.count(Self.icon) == 0)

        // At a company whose mail was never opened, there is no logo, and none is looked for.
        let never = RecipientSuggestion(name: "Cleo Marsh", address: "cleo@orchard.example")
        let initials = try await shown(never, photos: nil, icons: icons, settling: .milliseconds(300)) { _ in true }
        #expect(initials.count(Self.initials(never)) > 500)
        #expect(records.asked == ["example.com"] && sites.urls == asked, "A row asked for a logo")
    }

    /// Names a logo on each company's own site, and records the domains asked for.
    private final class Records: CompanyLogoRecords {
        private let recorded = Mutex<[String]>([])
        var asked: [String] { recorded.withLock { $0 } }

        func logoURL(for mainDomain: String) async throws -> URL? {
            recorded.withLock { $0.append(mainDomain) }
            return URL(string: "https://\(mainDomain)/logo.svg")
        }
    }

    // MARK: No request

    /// The compose sheet opens and shows people in To, Cc and Bcc: one whose icon is held, and two who wrote verified
    /// mail that was never opened. No site is asked, and the tables of opened domains and asked hosts stay as they were.
    @Test func composingAsksNoSiteAndRecordsNoDomain() async throws {
        let store = try ComposeFixture.store()
        let icons = icons(store)
        try await open(["news@fernway.example"], in: store, icons)
        let unopened = ["bea@orchard.example", "bea@news.orchard.example"]
        try store.apply(SyncBatch(messages: unopened.enumerated().map { message("u\($0)", from: $1) }))
        let asked = sites.urls, rows = try iconRows(store)
        #expect(!asked.isEmpty && rows.count == 2, "Opening mail records nothing, so this can't tell: \(asked), \(rows)")

        // Bea is a contact with no photo; the two are suggested from their mail, which names nobody.
        let bea = FakeContacts.Person(name: Self.bea.name, addresses: [Self.bea.address])
        let sender = Self.initials(RecipientSuggestion(name: "", address: unopened[0]))
        let photos = ContactPhotos(contacts: FakeContacts(access: .allowed))
        let model = ComposeOpener.newMail(on: store, contacts: FakeContacts(access: .allowed, people: [bea]))
        model.toggleCopyFields()
        let screen = try show(ComposeView(model: model) {}, photos, icons)
        defer { screen.close() }
        for field in [ComposeModel.Field.to, .cc, .bcc] {
            // The sheet reports its own cursor, which a test's window may never give it, so say where it is.
            model.focusMoved(to: field)
            switch field {
            case .cc: model.cc = "bea"
            case .bcc: model.bcc = "bea"
            default: model.to = "bea"
            }
            for _ in 0..<500 where model.suggestionsField != field { try await Task.sleep(for: .milliseconds(10)) }
            let shown = try await draw(screen) {
                $0.count(Self.icon) > 500 && $0.count(sender) > 500
            }
            Attachment.record(try #require(shown.image.pngData()), named: "compose-suggestions-\(field).png")
            #expect(model.suggestionsField == field && model.suggestions.count == 3)
            #expect(shown.count(Self.icon) > 500, "\(field): the held icon doesn't show")
            #expect(shown.count(sender) > 500, "\(field): a domain never opened shows no initials")
        }
        // Time for a walk to have begun.
        try await Task.sleep(for: .milliseconds(500))
        #expect(sites.urls == asked, "Compose asked a site")
        #expect(try iconRows(store) == rows, "Compose wrote to the icon tables")
    }

    // MARK: The sheet

    /// The compose sheet the main view presents hands its photos and icons to the rows: typing in To shows Bruno's photo,
    /// a held icon and initials. The sheet comes up by a `mailto:` link, on the path New Mail's sheet takes. A sheet that
    /// isn't given them shows only initials.
    @Test func theAppsComposeSheetShowsAPhotoAHeldIconAndInitials() async throws {
        let store = try ComposeFixture.store()
        let icons = icons(store)
        try await open(["news@fernway.example"], in: store, icons)
        let billing = "billing@shop.example.com"
        try store.apply(SyncBatch(messages: [message("bea", from: Self.bea.address), message("billing", from: billing)]))
        let mail = MailModel(
            store: store, syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(), sender: FakeMailSender(),
            drafts: .temporary(), contacts: FakeContacts(access: .allowed), domainIcons: icons)
        let opener = ComposeOpener(mail: mail)
        let auth = AuthModel(
            setup: .notConfigured(.missing(setting: AppConfig.Setting.clientID)), secrets: InMemorySecretStore(),
            onSignOut: {})
        await KeyWindowTurn.take()
        defer { KeyWindowTurn.give() }
        let host = try ImageHost()
        defer { host.close() }
        host.window.rootViewController = UIHostingController(rootView: MainView(auth: auth, mail: mail, composeOpener: opener))
        host.window.makeKeyAndVisible()
        let link = try #require(URL(string: "mailto:?subject=Hello"))
        opener.open(try #require(MailtoLink(link)))

        // A new mail opens with the cursor in To.
        var typing: UITextView?
        for _ in 0..<500 where typing == nil {
            typing = host.window.rootViewController?.presentedViewController.flatMap { Self.focusedText(in: $0.view) }
            if typing == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        try #require(typing, "The compose sheet has no cursor").insertText("b")

        // Only the sheet, since the inbox behind it has avatars of its own.
        let sheet = try #require(host.window.rootViewController?.presentedViewController?.view)
        let initials = Self.initials(RecipientSuggestion(name: "", address: billing))
        let colors = [Self.sky, Self.icon, initials]
        let shown = try await draw(sheet) { pixels in colors.allSatisfy { pixels.count($0) > 500 } }
        Attachment.record(try #require(shown.image.pngData()), named: "app-compose-sheet-suggestions.png")
        #expect(shown.count(initials) > 500, "The suggestions never showed, so this can't tell")
        #expect(shown.count(Self.sky) > 500, "The sheet's rows have no photos")
        #expect(shown.count(Self.icon) > 500, "The sheet's rows have no icons")
    }

    private static func focusedText(in view: UIView) -> UITextView? {
        if let text = view as? UITextView, text.isFirstResponder { return text }
        return view.subviews.lazy.compactMap { focusedText(in: $0) }.first
    }

    // MARK: Layout

    /// The row beside one drawn as it was before it had an avatar: as tall, with the same pixels everywhere but in the
    /// circle, which is as large as the old one, and so 40 points at the default text size.
    @Test(arguments: DynamicTypeSize.allCases)
    func theRowKeepsItsHeightAndItsLines(size: DynamicTypeSize) throws {
        for person in [Self.ada, RecipientSuggestion(name: "", address: "ada@example.com")] {
            // Covered, since `ImageRenderer` can't draw the mark that blacks the row out of a bug report.
            let row = try image(
                of: RecipientSuggestionList(suggestions: [person]) { _ in }.environment(\.mailIsCovered, true), size)
            let old = try image(of: OldRow(suggestion: person), size)
            Attachment.record(try #require(row.pngData()), named: "suggestion-row-\(size).png")
            #expect(row.size == old.size, "\(size): \(row.size) now, \(old.size) before")
            let circle = try #require(try Pixels(row).bounds(Self.initials(person)), "\(size): no avatar")
            let before = try #require(try Pixels(old).bounds(OldRow.fill), "\(size): no old circle")
            #expect(
                abs(circle.midX - before.midX) <= 0.5 && abs(circle.midY - before.midY) <= 0.5
                    && abs(circle.width - before.width) <= 1 && abs(circle.height - before.height) <= 1,
                "\(size): the circle is \(circle), and was \(before)")
            if size == .large { #expect(abs(circle.width - 40) <= 1, "\(circle)") }
            let lines = CGRect(x: before.maxX + 1, y: 0, width: row.size.width - before.maxX - 1, height: row.size.height)
            #expect(try pixels(row, in: lines) == pixels(old, in: lines), "\(size): the lines moved")
        }
    }

    /// The row as it was, with its circle in a plain colour.
    private struct OldRow: View {
        static let fill = Color(hex: 0x00C800)
        let suggestion: RecipientSuggestion
        @ScaledMetric(relativeTo: .body) private var circle = 40

        var body: some View {
            // The two lines as the list shows them: the name over the address, or the address alone.
            let name = suggestion.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let lines = name.isEmpty
                ? (first: suggestion.address, second: String?.none) : (first: name, second: suggestion.address)
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Circle().fill(Self.fill).frame(width: circle, height: circle)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(lines.first).font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        if let second = lines.second {
                            Text(second).font(.subheadline).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                Divider().padding(.horizontal, 16)
            }
        }
    }

    // MARK: Helpers

    private static func initials(_ person: RecipientSuggestion) -> Color {
        DrawnInitials(sender: EmailAddress(name: person.name, address: person.address)).color
    }

    private func icons(_ store: MailStore, records: Records? = nil) -> DomainIcons {
        DomainIcons(store: store, fetcher: DomainIconFetcher(transport: sites), logoRecords: records, folder: folder,
                    isOnline: { true })
    }

    private func iconsOnDisk(from address: String) async throws -> DomainIcons {
        let store = try MailStore.inMemory()
        let icons = icons(store)
        try await open([address], in: store, icons)
        return icons
    }

    /// Stores verified mail from each address and opens it, as a thread does, until the first one's icon is held.
    private func open(_ addresses: [String], in store: MailStore, _ icons: DomainIcons) async throws {
        let shared = try #require(SharedMailboxDomains.bundled)
        try store.apply(SyncBatch(messages: addresses.enumerated().map { message("o\($0)", from: $1) }))
        icons.opened(try store.recordOpenedDomains(messageIDs: addresses.indices.map { "o\($0)" }, at: .now) {
            shared.contains($0)
        })
        // Until a deadline, not for 500 tries of 10 ms, which a loaded 3-core runner can end before the walk does.
        let deadline = ContinuousClock.now + .seconds(30)
        while try store.picturesFound() == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(try store.picturesFound() > 0, "The icon never came")
    }

    private func message(_ id: String, from address: String) -> Message {
        Message(
            id: id, threadID: id, internalDate: Date(timeIntervalSince1970: 1_797_000_000),
            labelIDs: [PillarStore.Label.inboxID], snippet: "",
            headers: MessageHeaders(subject: "News", from: EmailAddress(address: address)), dmarcVerdict: .pass)
    }

    /// Every row of the two tables the icons keep, as text.
    private func iconRows(_ store: MailStore) throws -> [String] {
        try store.reader.read { db in
            try ["openedDomain", "iconHost"].flatMap { table in
                try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY 1").map { "\(table) \($0)" }
            }
        }
    }

    private func show(_ view: some View, _ photos: ContactPhotos?, _ icons: DomainIcons) throws -> ImageHost {
        let host = try ImageHost()
        host.window.rootViewController = UIHostingController(
            rootView: view.environment(\.contactPhotos, photos).environment(\.domainIcons, icons))
        return host
    }

    /// A list of one person in a window, once `accept` takes it, or after about 5 seconds.
    private func shown(
        _ person: RecipientSuggestion, photos: ContactPhotos?, icons: DomainIcons, settling: Duration = .zero,
        until accept: (Pixels) -> Bool
    ) async throws -> Pixels {
        let screen = try show(RecipientSuggestionList(suggestions: [person]) { _ in }, photos, icons)
        defer { screen.close() }
        try await Task.sleep(for: settling)
        return try await draw(screen, until: accept)
    }

    private func draw(_ host: ImageHost, until accept: (Pixels) -> Bool) async throws -> Pixels {
        try await draw(host.window, until: accept)
    }

    private func draw(_ view: UIView, until accept: (Pixels) -> Bool) async throws -> Pixels {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        for tries in 1... {
            view.layoutIfNeeded()
            let pixels = try Pixels(UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
                view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
            })
            if accept(pixels) || tries == 50 { return pixels }
            try await Task.sleep(for: .milliseconds(100))
        }
        fatalError("Unreachable")
    }

    private func image(of view: some View, _ size: DynamicTypeSize) throws -> UIImage {
        let renderer = ImageRenderer(content: view.frame(width: 350).environment(\.dynamicTypeSize, size))
        renderer.scale = 3
        return try #require(renderer.uiImage)
    }

    /// The bytes of `box`, in points.
    private func pixels(_ image: UIImage, in box: CGRect) throws -> Data {
        let scaled = box.applying(CGAffineTransform(scaleX: image.scale, y: image.scale)).integral
        let part = try #require(image.cgImage?.cropping(to: scaled))
        return try #require(UIImage(cgImage: part).pngData())
    }
}
