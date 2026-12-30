import ComposeFeature
import PillarAvatars
import PillarContacts
import PillarStore
import PillarSync
import PillarUI
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// The avatar on each recipient's chip (decision 0136), by the rule and on the made-up people, sites and icons of the
/// suggestions' avatars, above.
extension RecipientAvatarTests {
    /// Bruno is a contact with a photo, Bea's company publishes a logo, Cleo's has only its website's icon, and mail from
    /// Ada's domain was never opened. The shipped list of top-level domains lacks `example`, so the logo is at
    /// `example.com` and the icon isn't replaced by one.
    private static let people = [
        (address: "bruno@example.com", color: sky), (address: "Bea@Example.com", color: TestLogo.color),
        (address: "cleo@fernway.example", color: icon), (address: "ada@orchard.example", color: orchard),
    ]
    private static let orchard = initials(RecipientSuggestion(name: "", address: "ada@orchard.example"))

    @MainActor private struct Sources {
        let store: MailStore
        let icons: DomainIcons
        let photos = ContactPhotos(contacts: FakeContacts(access: .allowed))
        let records: Records
    }

    /// The people's photos, logo and icon as the phone holds them once their companies' verified mail was opened.
    private func sources() async throws -> Sources {
        let store = try ComposeFixture.store(), records = Records()
        let icons = icons(store, records: records)
        try await open(["news@example.com", "news@fernway.example"], in: store, icons)
        try await waitUntilIdle(icons)
        try #require(try store.picturesFound() >= 2, "Not both pictures came")
        return Sources(store: store, icons: icons, records: records)
    }

    private func field(_ model: ComposeModel, _ field: ComposeModel.Field = .to) -> some View {
        RecipientChipField(model: model, field: field, name: "To") { _ in } entry: { EmptyView() }
    }

    /// The field with one chip of `text`, 350 points wide.
    private func chip(_ text: String, on store: MailStore) throws -> some View {
        let model = ComposeOpener.newMail(on: store)
        model.to = "\(text), "
        try #require(model.list(.to).chips.map(\.text) == [text])
        return field(model)
    }

    /// `view` drawn at `size` with what `sources` hold in memory, since `ImageRenderer` runs no task that would look.
    private func drawn(_ view: some View, _ size: DynamicTypeSize, _ sources: Sources? = nil) throws -> UIImage {
        let renderer = ImageRenderer(content: view.frame(width: 350, alignment: .leading)
            .environment(\.contactPhotos, sources?.photos).environment(\.domainIcons, sources?.icons)
            .environment(\.dynamicTypeSize, size))
        renderer.scale = 3
        return try #require(renderer.uiImage)
    }

    /// A mail that gives its sender a name, which the chips then know.
    private func mail(from: EmailAddress) -> Message {
        Message(
            id: "named", threadID: "named", internalDate: Date(timeIntervalSince1970: 1_797_000_000),
            labelIDs: [PillarStore.Label.inboxID], snippet: "", headers: MessageHeaders(subject: "Lunch", from: from))
    }

    // MARK: Which picture, where

    /// At every text size, a chip has its recipient's picture at its leading edge, as tall as one line of its text: a
    /// contact's photo, a held logo, a held icon, or initials.
    @Test func aChipShowsItsRecipientsPictureAsTallAsALineAtItsLeadingEdge() async throws {
        let sources = try await sources()
        // On screen first, which looks them all up.
        let model = ComposeOpener.newMail(on: sources.store)
        model.to = Self.people.map(\.address).joined(separator: ", ") + ", "
        let screen = try show(field(model), sources.photos, sources.icons)
        defer { screen.close() }
        _ = try await draw(screen) { shown in Self.people.allSatisfy { shown.count($0.color) > 100 } }

        for (address, color) in Self.people {
            for size in DynamicTypeSize.allCases {
                let image = try drawn(chip(address, on: sources.store), size, sources), line = chipLineHeight(size)
                if size == .large || size == .accessibility5 {
                    Attachment.record(try #require(image.pngData()), named: "chip-\(address)-\(size).png")
                }
                let picture = try #require(try Pixels(image).bounds(color), "\(address) at \(size): no picture")
                let circle = CGRect(x: 2, y: 2, width: line, height: line), seen = "\(address) at \(size): \(picture) in \(circle)"
                #expect(circle.insetBy(dx: -0.5, dy: -0.5).contains(picture), "\(seen)")
                // The sky is only the photo's top, and a company's picture has an edge of half a point drawn over it.
                let height = color == Self.sky ? picture.width : picture.height
                #expect(abs(picture.width - line) <= 2.5 && abs(height - line) <= 2.5, "\(seen)")
            }
        }
    }

    /// Text that isn't an address has nobody to show: its chip draws as it did before chips had avatars.
    @Test(arguments: [DynamicTypeSize.large, .accessibility3])
    func aChipThatIsNotAnAddressShowsNoAvatar(size: DynamicTypeSize) throws {
        let shown = try drawn(chip("cleo", on: ComposeFixture.store()), size)
        let before = try drawn(ChipBefore(text: "cleo", isAddress: false), size)
        #expect(try Pixels(shown).count(Self.initials(RecipientSuggestion(name: "", address: "cleo"))) == 0)
        #expect(shown.size == before.size && shown.pngData() == before.pngData())
    }

    // MARK: Layout

    /// A chip of one line is as tall as it was without an avatar, at every text size, and the field's name beside it
    /// stays level with its text.
    @Test(arguments: DynamicTypeSize.allCases)
    func theAvatarMakesAChipNoTallerAndLeavesTheFieldsNameInPlace(size: DynamicTypeSize) throws {
        func row(_ chip: some View) -> some View {
            HStack(alignment: .firstTextBaseline) {
                Text("To").fixedSize()
                chip
            }
            // Room for one line at the largest size, however tall a line, and so the avatar, is there.
            .frame(width: 700, alignment: .leading)
        }
        let now = try drawn(row(chip("a@b.co", on: ComposeFixture.store())), size)
        let before = try drawn(row(ChipBefore(text: "a@b.co", isAddress: true)), size)
        #expect(now.size.height == before.size.height, "\(now.size) now, \(before.size) before")
        #expect(try Pixels(now).count(Self.initials(RecipientSuggestion(name: "", address: "a@b.co"))) > 500, "No avatar")
        let name = CGRect(x: 0, y: 0, width: chipLineHeight(size) * 0.7, height: now.size.height)
        #expect(try pixels(now, in: name) == pixels(before, in: name), "The field's name moved")
    }

    /// A sender can put line breaks in the name they give. At an accessibility size, where a label can take many lines,
    /// the avatar is still as tall as one.
    @Test func aNameWithLineBreaksDoesntGrowTheAvatar() async throws {
        let store = try ComposeFixture.store(), name = "Ada\nof\nthe\nOrchard"
        try store.apply(SyncBatch(messages: [mail(from: EmailAddress(name: name, address: "ada@orchard.example"))]))
        let model = ComposeOpener.newMail(on: store)
        model.to = "ada@orchard.example, "
        try await wait("the name") { model.chipLabel(model.list(.to).chips[0]) == name }
        let line = chipLineHeight(.accessibility1)
        let image = try drawn(field(model), .accessibility1)
        #expect(image.size.height > line * 3, "The name takes one line, so this can't tell")
        let circle = try #require(try Pixels(image).bounds(Self.orchard), "No avatar")
        #expect(abs(circle.height - line) <= 1, "\(circle), for a line of \(line)")
    }

    /// A chip as it was before it had an avatar.
    private struct ChipBefore: View {
        let text: String
        let isAddress: Bool
        @Environment(\.dynamicTypeSize) private var typeSize

        var body: some View {
            let shape = typeSize.isAccessibilitySize ? AnyShape(.rect(cornerRadius: 12)) : AnyShape(.capsule)
            Text(text)
                .lineLimit(1)
                .foregroundStyle(isAddress ? Theme.textPrimary : Theme.error)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(shape.fill(isAddress ? Theme.surface : Theme.error.opacity(0.12)))
                .overlay {
                    if !isAddress { shape.stroke(Theme.error, lineWidth: 1) }
                }
        }
    }

    // MARK: As the user works on the chips

    /// A tap selects a chip, which keeps its avatar. A second makes it the entry's text, with none, and nothing of the
    /// avatar stays registered for changes in Contacts or of the icons.
    @Test func aSelectedChipKeepsItsAvatarAndAnEditedOneHasNone() async throws {
        let sources = try await sources()
        for (address, color) in Self.people {
            let model = ComposeOpener.newMail(on: sources.store)
            model.to = "\(address), "
            let id = try #require(model.list(.to).chips.first).id
            let screen = try show(field(model), sources.photos, sources.icons)
            defer { screen.close() }
            #expect(try await draw(screen) { $0.count(color) > 100 }.count(color) > 100, "\(address): no avatar")
            try await wait("the avatar to register") {
                registered(sources.photos) == 1 && registered(sources.icons) == 1
            }

            model.tapChip(.to, id)
            let selected = try await draw(screen) { $0.count(Theme.tintFill) > 100 }
            #expect(selected.count(Theme.tintFill) > 100, "\(address): not selected")
            #expect(selected.count(color) > 100, "\(address): no avatar once selected")

            model.tapChip(.to, id)
            #expect(model.list(.to).chips.isEmpty && model.list(.to).entry == address)
            let edited = try await draw(screen) { $0.count(color) == 0 }
            #expect(edited.count(color) == 0, "\(address): an avatar while it is edited")
            try await wait("the avatar that went to leave") {
                registered(sources.photos) == 0 && registered(sources.icons) == 0
            }
        }
    }

    /// How many avatars `source`, a `ContactPhotos` or `DomainIcons`, tells of its changes. Read from the outside, since
    /// neither says. Nil when a name is no longer there, which no wait takes.
    private func registered(_ source: AnyObject) -> Int? {
        guard let changes = Mirror(reflecting: source).descendant("changes"),
              let avatars = Mirror(reflecting: changes).descendant("avatars") as? any Collection else { return nil }
        return avatars.count
    }

    // MARK: The sheet

    /// The compose sheet's chips each have their recipient's picture inside them, in To, Cc and Bcc.
    @Test func eachChipOfTheComposeSheetHasItsAvatarInIt() async throws {
        let sources = try await sources()
        for place in ["to", "cc", "bcc"] {
            let screen = try await ComposeScreen.newMail(on: sources.store, photos: sources.photos, icons: sources.icons)
            defer { screen.close() }
            if place != "to" {
                try screen.tap(ComposeView.ID.copyFields)
                try await screen.until("Bcc shows, with the cursor in Cc") {
                    screen.shows(ComposeView.ID.bcc) && screen.cursor == ComposeView.ID.cc
                }
                try await screen.focus(place == "cc" ? ComposeView.ID.cc : ComposeView.ID.bcc)
            }
            try await screen.type(Self.people.map(\.address).joined(separator: ", ") + ", ")
            let shown = try await draw(screen.window) { shown in Self.people.allSatisfy { shown.count($0.color) > 100 } }
            Attachment.record(try #require(shown.image.pngData()), named: "compose-chips-\(place).png")
            for (index, person) in Self.people.enumerated() {
                let chip = try #require(screen.elements("compose-\(place)-chip-\(index)").first, "\(place): no chip \(index)")
                #expect(chip.accessibilityValue == person.address)
                let picture = try #require(shown.bounds(person.color), "\(place): no picture for \(person.address)")
                let frame = chip.accessibilityFrame
                #expect(
                    frame.insetBy(dx: -1, dy: -1).contains(picture) && picture.midX < frame.minX + frame.height,
                    "\(place): \(person.address)'s picture is at \(picture), and its chip at \(frame)")
            }
        }
    }

    // MARK: VoiceOver

    /// A chip reads as it did before it had an avatar, whichever picture it shows, and the avatar is no element of its own.
    @Test func aChipWithAnAvatarReadsAsItDid() async throws {
        let sources = try await sources()
        try sources.store.apply(SyncBatch(messages: [mail(from: EmailAddress(name: "Bruno Quill", address: "bruno@example.com"))]))
        let model = ComposeOpener.newMail(on: sources.store)
        model.focusMoved(to: .to)
        model.setEntry(.to, "bruno@example.com, Bea@Example.com, cleo@fernway.example, ada@orchard.example, cleo, ")
        model.tapChip(.to, model.list(.to).chips[3].id)
        try await wait("the name") { model.chipLabel(model.list(.to).chips[0]) == "Bruno Quill" }
        let screen = try show(field(model), sources.photos, sources.icons)
        defer { screen.close() }
        let shown = try await draw(screen) { shown in Self.people.allSatisfy { shown.count($0.color) > 100 } }
        #expect(Self.people.allSatisfy { shown.count($0.color) > 100 }, "Not every avatar shows")

        // In a window of its own, which draws the same pictures from memory.
        let chips = try accessibilityElements(of: field(model).environment(\.contactPhotos, sources.photos)
            .environment(\.domainIcons, sources.icons)) { element in
            [
                element.accessibilityLabel, element.accessibilityValue, element.accessibilityHint,
                element.accessibilityTraits.contains(.button) ? "button" : nil,
                element.accessibilityTraits.contains(.selected) ? "selected" : nil,
                element.accessibilityTraits.contains(.image) ? "image" : nil,
                element.accessibilityCustomActions?.map(\.name).joined(separator: ", "),
            ].compactMap(\.self)
        }
        let hint = "Selects this recipient"
        #expect(chips == [
            ["Bruno Quill", "bruno@example.com", hint, "button", "Remove"],
            ["Bea@Example.com", "Bea@Example.com", hint, "button", "Remove"],
            ["cleo@fernway.example", "cleo@fernway.example", hint, "button", "Remove"],
            ["ada@orchard.example", "ada@orchard.example", "Edits this recipient", "button", "selected", "Remove"],
            ["Not an address: cleo", "cleo", hint, "button", "Remove"],
        ])
    }

    // MARK: No request

    /// Adding, selecting, editing and removing chips, and opening a kept draft with chips, ask no site and look no record
    /// up, for domains whose pictures are held and for ones never opened, and leave the icons' and logos' tables as they
    /// were.
    @Test func chipsAskNoSiteLookNoRecordUpAndRecordNoDomain() async throws {
        let sources = try await sources(), store = sources.store
        let asked = sites.urls, looked = sources.records.asked, rows = try iconRows(store)
        #expect(!asked.isEmpty && !looked.isEmpty && !rows.isEmpty, "Opening mail records nothing, so this can't tell")

        let drafts = DraftStore.temporary()
        let model = ComposeOpener.newMail(on: store, drafts: drafts)
        model.toggleCopyFields()
        let screen = try show(ComposeView(model: model) {}, sources.photos, sources.icons)
        defer { screen.close() }
        for (place, person) in zip([ComposeModel.Field.to, .cc, .bcc], ["dev", "eve", "finn"]) {
            model.focusMoved(to: place)
            // Added: one whose picture is held, and two at domains never opened, one of them below the other.
            model.setEntry(place, "\(person)@fernway.example, \(person)@orchard.example, \(person)@news.orchard.example, ")
            let chips = model.list(place).chips
            try #require(chips.count == 3)
            let color = Self.initials(RecipientSuggestion(name: "", address: "\(person)@orchard.example"))
            let shown = try await draw(screen) { $0.count(Self.icon) > 100 && $0.count(color) > 100 }
            #expect(shown.count(Self.icon) > 100 && shown.count(color) > 100, "\(place): the chips' avatars don't show")
            // Selected, edited to another domain never opened, and removed.
            model.tapChip(place, chips[2].id)
            model.tapChip(place, chips[2].id)
            model.setEntry(place, "\(person)@meadow.example, ")
            #expect(model.list(place).chips.map(\.text).contains("\(person)@meadow.example"))
            _ = try await draw(screen) { _ in true }
            model.removeChip(place, chips[1].id)
            _ = try await draw(screen) { _ in true }
        }

        let kept = try #require(drafts.load(in: store), "No draft was kept")
        let reopened = ComposeOpener(
            store: store, sender: FakeMailSender(), drafts: drafts, attachments: FakeAttachmentCache(), contacts: nil,
            installHooks: { _, _ in }
        ).compose(kept)
        #expect(reopened.list(.to).chips.map(\.text) == ["dev@fernway.example", "dev@meadow.example"])
        // The cursor in To, as after a tap on its summary, shows its chips.
        reopened.focusMoved(to: .to)
        let again = try show(ComposeView(model: reopened) {}, sources.photos, sources.icons)
        defer { again.close() }
        let meadow = Self.initials(RecipientSuggestion(name: "", address: "dev@meadow.example"))
        let shown = try await draw(again) { $0.count(Self.icon) > 100 && $0.count(meadow) > 100 }
        Attachment.record(try #require(shown.image.pngData()), named: "compose-chips-kept-draft.png")
        #expect(shown.count(Self.icon) > 100 && shown.count(meadow) > 100, "The kept draft's chips have no avatars")

        // A fixed time, since this proves that nothing happens: long enough for a walk to have begun.
        try await Task.sleep(for: .milliseconds(500))
        #expect(isIdle(sources.icons), "A lookup is under way")
        #expect(sites.urls == asked, "Compose asked a site")
        #expect(sources.records.asked == looked, "Compose looked a company's record up")
        #expect(try iconRows(store) == rows, "Compose wrote to the icons' or logos' tables")
    }
}
