import AppKit
import PillarStore
import PillarSync
import PillarUI
import SwiftUI
import Testing
@testable import ComposeFeature

/// The compose views both apps show (the recipient chips, the suggestions under them and an attachment's preview), in a
/// window on the Mac, by what VoiceOver has of them: the same strings as on the iPhone, which the UI tests read.
/// Made-up people and files on example.com.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(10)))
struct ComposeViewsTests {
    static let mayaChen = RecipientSuggestion(name: "Maya Chen", address: "maya@example.com")
    static let studioMaya = RecipientSuggestion(name: "Maya Chen", address: "mchen@studio.example.com")

    // MARK: Identifiers

    /// The UI tests, which can't import the module, write the identifiers out: these are the views' own. Without this,
    /// a UI test that looks for one that no longer exists would fail only when main runs the UI tests.
    @Test func theWrittenOutIdentifiersAreTheViews() {
        #expect(RecipientSuggestionList.ID.list == "compose-suggestions")
        #expect(RecipientSuggestionList.ID.row(2) == "compose-suggestion-2")
        #expect(RecipientSuggestionList.ID.contacts == "compose-suggest-contacts")
        #expect(RecipientChipField<EmptyView>.ID.chip("to", 1) == "compose-to-chip-1")
        #expect(RecipientChipField<EmptyView>.ID.chip("bcc", 0) == "compose-bcc-chip-0")
        #expect(ComposeAttachmentPreview.ID.attachment(3) == "compose-attachment-3")
        #expect(ComposeAttachmentPreview.ID.removeAttachment(3) == "compose-remove-attachment-3")
        #expect(ComposeAttachmentPreview.ID.loadingPhoto(3) == "compose-loading-photo-3")
    }

    /// The views draw those identifiers, each on the element the UI tests look for.
    @Test func theViewsCarryTheirIdentifiers() async throws {
        let suggestions = try await elements(
            of: RecipientSuggestionList(
                suggestions: [Self.mayaChen, Self.studioMaya], offersContacts: true) { _ in }
        ) { $0.contains { $0.id == "compose-suggest-contacts" } }
        #expect(
            suggestions.map(\.id).filter { $0.hasPrefix("compose-suggest") }
                == ["compose-suggestions", "compose-suggestion-0", "compose-suggestion-1", "compose-suggest-contacts"],
            "\(suggestions)")

        let model = try composeModel()
        model.setEntry(.to, "ada@example.com, cleo, ")
        let chips = try await elements(
            of: RecipientChipField(model: model, field: .to, name: "To") { _ in } entry: { EmptyView() }
        ) { $0.count >= 2 }
        #expect(chips.map(\.id) == ["compose-to-chip-0", "compose-to-chip-1"], "\(chips)")

        let preview = try await elements(
            of: VStack {
                ComposeAttachmentPreview(
                    filename: "Hall plan.png", mimeType: "image/png", detail: "12 KB", state: nil, thumbnailFile: nil,
                    accessibilityLabel: "Hall plan.png, 12 KB", index: 1, canRemove: true) {}
                ComposeLoadingPhotoPreview(index: 0)
            }
        ) { $0.contains { $0.id == "compose-loading-photo-0" } }
        #expect(preview.map(\.id).contains("compose-attachment-1"), "\(preview)")
        #expect(preview.map(\.id).contains("compose-remove-attachment-1"), "\(preview)")
        #expect(preview.map(\.id).contains("compose-loading-photo-0"), "\(preview)")
    }

    // MARK: What VoiceOver reads

    /// A row is one button that reads the name, then the full address.
    @Test func aSuggestionIsOneButtonReadingItsNameThenItsAddress() async throws {
        let rows = try await elements(
            of: RecipientSuggestionList(suggestions: [Self.studioMaya]) { _ in }
        ) { $0.contains { $0.id == "compose-suggestion-0" } }
        #expect(rows.first { $0.id == "compose-suggestion-0" }?.label == "Maya Chen, mchen@studio.example.com", "\(rows)")
    }

    /// A chip is one element that reads its text and its address. The avatar in an address's chip is none of its own.
    @Test func aChipReadsItsAddressAndNothingOfItsAvatar() async throws {
        let model = try composeModel()
        model.setEntry(.to, "ada@example.com, cleo, ")
        let chips = try await elements(
            of: RecipientChipField(model: model, field: .to, name: "To") { _ in } entry: { EmptyView() }
        ) { $0.count >= 2 }
        #expect(chips == [
            Element(id: "compose-to-chip-0", label: "ada@example.com", value: "ada@example.com"),
            Element(id: "compose-to-chip-1", label: "Not an address: cleo", value: "cleo"),
        ])
    }

    /// An attachment's preview reads the label it is given, and its button says which file it removes.
    @Test func anAttachmentReadsItsLabelAndItsRemoveButtonItsFile() async throws {
        let preview = try await elements(
            of: ComposeAttachmentPreview(
                filename: "Hall plan.png", mimeType: "image/png", detail: "12 KB", state: nil, thumbnailFile: nil,
                accessibilityLabel: "Hall plan.png, 12 KB", index: 0, canRemove: true) {}
        ) { $0.contains { $0.id == "compose-remove-attachment-0" } }
        #expect(preview.first { $0.id == "compose-attachment-0" }?.label == "Hall plan.png, 12 KB", "\(preview)")
        #expect(preview.first { $0.id == "compose-remove-attachment-0" }?.label == "Remove Hall plan.png", "\(preview)")
        let loading = try await elements(of: ComposeLoadingPhotoPreview(index: 0)) { !$0.isEmpty }
        #expect(loading.first { $0.id == "compose-loading-photo-0" }?.label == ComposeModel.loadingPhotoLabel, "\(loading)")
    }

    // MARK: Black in a bug report (decisions 0041 and 0047)

    /// Each row of the suggestions, each chip and an attachment's preview is one mark of `redactedMail()`: mail in a bug
    /// report's screenshot. The "Suggest from Contacts" row and a loading photo show none.
    @Test func theMailIsMarkedAndTheRestIsNot() async throws {
        let rows = Marks()
        _ = try await elements(
            of: RecipientSuggestionList(suggestions: [Self.mayaChen, Self.studioMaya], offersContacts: true) { _ in }
                .environment(\.mailRedactor, redactor(rows))
        ) { _ in rows.count >= 2 }
        #expect(rows.count == 2, "\(rows.count) marks for two suggestions and the Contacts row")

        let model = try composeModel()
        model.setEntry(.to, "ada@example.com, cleo, ")
        let chips = Marks()
        _ = try await elements(
            of: RecipientChipField(model: model, field: .to, name: "To") { _ in } entry: { EmptyView() }
                .environment(\.mailRedactor, redactor(chips))
        ) { _ in chips.count >= 2 }
        #expect(chips.count == 2, "\(chips.count) marks for two chips")

        let preview = Marks()
        _ = try await elements(
            of: ComposeAttachmentPreview(
                filename: "Hall plan.png", mimeType: "image/png", detail: "12 KB", state: nil, thumbnailFile: nil,
                accessibilityLabel: "Hall plan.png", index: 0, canRemove: true) {}
                .environment(\.mailRedactor, redactor(preview))
        ) { _ in preview.count >= 1 }
        #expect(preview.count == 1, "\(preview.count) marks for one preview")

        let loading = Marks()
        _ = try await elements(
            of: ComposeLoadingPhotoPreview(index: 0).environment(\.mailRedactor, redactor(loading))
        ) { !$0.isEmpty }
        #expect(loading.count == 0)
    }

    private final class Marks { var count = 0 }

    private func redactor(_ marks: Marks) -> MailRedactor {
        MailRedactor {
            marks.count += 1
            return AnyView(Color.clear)
        }
    }

    // MARK: Layout

    /// The chips wrap onto more lines when they don't fit one, and every chip stays within the field's width.
    @Test func theChipsWrapWithinTheFieldsWidth() {
        let flow = RecipientFlow(spacing: 6)
        let sizes = [CGSize(width: 150, height: 28), CGSize(width: 150, height: 28), CGSize(width: 500, height: 28)]
        let frames = flow.frames(sizes: sizes, entry: nil, width: 320)
        #expect(frames[0].minY == frames[1].minY, "Two chips that fit one line don't share it")
        #expect(frames[2].minY > frames[1].maxY, "A chip that doesn't fit stayed on the line")
        #expect(frames.allSatisfy { $0.maxX <= 320 }, "A chip is wider than the field")
    }

    @Test func theEntryTakesTheRestOfItsLineOrALineOfItsOwn() {
        let flow = RecipientFlow(spacing: 6)
        let chip = CGSize(width: 150, height: 28)
        let roomy = flow.frames(sizes: [chip, CGSize(width: 10, height: 22)], entry: 1, width: 320)
        #expect(roomy[1].minY < roomy[0].maxY && roomy[1].maxX == 320)
        let tight = flow.frames(
            sizes: [CGSize(width: 280, height: 28), CGSize(width: 10, height: 22)], entry: 1, width: 320)
        #expect(tight[1].minY > tight[0].maxY && tight[1].width == 320)
        // A long entry measured on one line at the field's width wraps onto two in the rest of a chip's line.
        let wrapped = flow.frames(sizes: [chip, CGSize(width: 300, height: 22)], entry: 1, width: 320) {
            $0 < 300 ? 44 : 22
        }
        #expect(wrapped[1].minY < wrapped[0].maxY && wrapped[1].width == 164 && wrapped[1].height == 44)
    }

    /// A chip's text breaks after the `@` and each `.` with no hyphen it doesn't have, and between every two letters where
    /// asked. Only the drawn text changes: the iPhone's `RecipientChipFieldTests` draw it.
    @Test func aChipsLabelAllowsBreaksAfterItsAtAndDotsAndWhereAsked() {
        let zws = "\u{200B}"
        #expect(RecipientChipField<EmptyView>.shown("mchen@studio.example.com")
                == "mchen@\(zws)studio.\(zws)example.\(zws)com")
        #expect(RecipientChipField<EmptyView>.shown("a@b.c", breaksBetweenLetters: true)
                == "a\(zws)@\(zws)\(zws)b\(zws).\(zws)\(zws)c")
    }

    // MARK: Suggestions

    @Test func aRowShowsTheNameOverTheAddressAndReadsThemInThatOrder() {
        #expect(RecipientSuggestionList.lines(Self.studioMaya) == ("Maya Chen", "mchen@studio.example.com"))
        #expect(RecipientSuggestionList.accessibilityLabel(Self.studioMaya) == "Maya Chen, mchen@studio.example.com")
    }

    @Test func aPersonWithNoNameShowsTheAddressFirst() {
        let cleo = RecipientSuggestion(name: " ", address: "cleo@example.com")
        #expect(RecipientSuggestionList.lines(cleo) == ("cleo@example.com", nil))
        #expect(RecipientSuggestionList.accessibilityLabel(cleo) == "cleo@example.com")
    }

    // MARK: Attachments

    /// The thumbnail is made off the main thread, from the file, as a square of the side asked: a wide image's
    /// middle, so the filled preview is no wider than its square, nor its frame for VoiceOver (PILLAR-333). One no
    /// larger than asked is its shorter side square. A file that isn't an image gives none.
    @Test func aThumbnailIsMadeOffTheMainThreadAsASquareOfItsSide() async throws {
        let png = try pickedFile("Hall plan.png", FakeGmailServer.logo)
        let image = try #require(await ComposeAttachmentThumbnail.thumbnail(of: png, side: 40))
        #expect(image.width == 40 && image.height == 40, "The 160 by 48 logo's thumbnail is \(image.width) by \(image.height)")
        let small = try #require(await ComposeAttachmentThumbnail.thumbnail(of: png, side: 120))
        #expect(small.width == 48 && small.height == 48, "Got \(small.width) by \(small.height)")
        let text = try pickedFile("notes.txt", Data("Not an image.\n".utf8))
        #expect(await ComposeAttachmentThumbnail.thumbnail(of: text, side: 40) == nil)
    }

    /// Each preview's state draws: an image with its thumbnail, a file with its type's icon, one downloading, one that
    /// needs a connection, one that failed, and a photo still loading. Each is in a window, so its body, and every body
    /// under it, runs with its state and environment installed.
    @Test func eachPreviewStateRenders() async throws {
        let png = try pickedFile("Hall plan.png", FakeGmailServer.logo)
        let image = try #require(await ComposeAttachmentThumbnail.thumbnail(of: png, side: 40))
        let states: [(String, String, ComposeModel.AttachmentState?, URL?)] = [
            ("Hall plan.png", "image/png", nil, png),
            ("Café notes.txt", "text/plain", nil, nil),
            ("receipt.txt", "text/plain", .fetching, nil),
            ("voucher.png", "image/png", .needsConnection, nil),
            ("A very long name for a made-up file of the spring fair.pdf", "application/pdf", .failed, nil),
        ]
        // A thumbnail is hidden from VoiceOver: the preview's own element reads for it.
        let thumbnail = try await elements(
            of: ComposeAttachmentThumbnail(file: png, systemImage: "photo", thumbnail: image)
        ) { _ in true }
        #expect(thumbnail.isEmpty, "\(thumbnail)")
        for (index, (name, type, state, file)) in states.enumerated() {
            let shown = try await elements(
                of: ComposeAttachmentPreview(
                    filename: name, mimeType: type, detail: "12 KB", state: state, thumbnailFile: file,
                    accessibilityLabel: name, index: index, canRemove: true) {}
            ) { $0.contains { $0.id == "compose-attachment-\(index)" } }
            #expect(shown.contains { $0.id == "compose-attachment-\(index)" && $0.label == name }, "\(name): \(shown)")
        }
    }

    // MARK: Hosting

    private func composeModel() throws -> ComposeModel {
        ComposeModel(
            store: try ComposeFixture.store(), sender: FakeMailSender(), drafts: .temporary(), cache: FakeAttachmentCache(),
            draft: nil, prefilled: nil, suggest: { _ in [] })
    }

    private struct Element: Equatable {
        var id: String
        var label: String
        var value: String
    }

    /// The accessibility elements under `view` that have an identifier, a label or a value, once `ready` takes them.
    private func elements(of view: some View, until ready: ([Element]) -> Bool) async throws -> [Element] {
        // SwiftUI makes them only once something asks for them, as VoiceOver does by setting this. By its selector, since
        // the method is deprecated for elements, with nothing in its place for an app's own attribute.
        func askForElements(_ asks: Bool) {
            NSApplication.shared.perform(
                NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: asks, with: "AXEnhancedUserInterface")
        }
        askForElements(true)
        defer { askForElements(false) }
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.layoutIfNeeded()
        // SwiftUI's own elements answer these without declaring NSAccessibilityProtocol.
        func text(_ key: String, of object: NSObject) -> String {
            guard object.responds(to: NSSelectorFromString(key)) else { return "" }
            return object.value(forKey: key) as? String ?? ""
        }
        func under(_ object: NSObject) -> [Element] {
            guard object.responds(to: NSSelectorFromString("accessibilityChildren")) else { return [] }
            let children = object.value(forKey: "accessibilityChildren") as? [NSObject] ?? []
            return children.flatMap { child in
                [Element(id: text("accessibilityIdentifier", of: child), label: text("accessibilityLabel", of: child),
                         value: text("accessibilityValue", of: child))] + under(child)
            }
            .filter { $0 != Element(id: "", label: "", value: "") }
        }
        try await waitForCompose("the view's elements", seen: { "It has \(under(host))." }) { ready(under(host)) }
        return under(host)
    }
}
