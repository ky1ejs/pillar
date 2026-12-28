import Foundation
import PillarStore
import PillarSync
import PillarUI
import SwiftUI
import Testing
@testable import Pillar

/// The recipient fields as chips (PILLAR-208): `ComposeModel`'s chips over the stored text, `RecipientList`, and the
/// chip field's layout. Made-up people on example.com.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct RecipientChipTests {
    nonisolated static let mayaChen = RecipientSuggestion(name: "Maya Chen", address: "maya@example.com")
    nonisolated static let studioMaya = RecipientSuggestion(name: "Maya Chen", address: "mchen@studio.example.com")
    nonisolated static let mayPatel = RecipientSuggestion(name: "May Patel", address: "may@example.com")

    private func model(
        draft: Draft? = nil, prefilled: Draft? = nil, sender: any MailSender = FakeMailSender(),
        drafts: DraftStore = .temporary(),
        suggest: @escaping @Sendable (String) async -> [RecipientSuggestion] = { _ in [] }
    ) throws -> ComposeModel {
        ComposeModel(
            store: try ComposeFixture.store(), sender: sender, drafts: drafts, cache: FakeAttachmentCache(),
            draft: draft, prefilled: prefilled, suggest: suggest)
    }

    /// Waits, a turn at a time, for `condition`, for up to about 2 seconds.
    private func settle(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    private func chips(_ model: ComposeModel, _ field: ComposeModel.Field = .to) -> [String] {
        model.list(field).chips.map(\.text)
    }

    // MARK: Criterion 1: each way of committing

    @Test func aPickedSuggestionIsAChipWithTheEntryAfterIt() async throws {
        let model = try model(suggest: { $0 == "may" ? [Self.mayaChen, Self.studioMaya] : [] })
        model.focusMoved(to: .to)
        model.setEntry(.to, "may")
        #expect(try await settle { !model.suggestions.isEmpty })
        model.pick(Self.studioMaya)
        #expect(chips(model) == ["mchen@studio.example.com"])
        #expect(model.list(.to).entry.isEmpty)
        #expect(model.list(.to).entryIndex == 1, "The entry isn't after the picked chip")
        #expect(model.focused == .to)
        #expect(model.name(for: "mchen@studio.example.com") == "Maya Chen")
    }

    @Test(arguments: [",", ";", " ", "\n"])
    func aSeparatorTurnsTheTypedAddressIntoAChip(_ separator: String) throws {
        let model = try model()
        model.focusMoved(to: .to)
        model.setEntry(.to, "ada@example.com")
        #expect(chips(model).isEmpty)
        model.setEntry(.to, "ada@example.com" + separator)
        #expect(chips(model) == ["ada@example.com"])
        #expect(model.list(.to).entry.isEmpty)
        model.setEntry(.to, "bru")
        #expect(model.list(.to).entry == "bru")
        #expect(model.to == "ada@example.com, bru")
    }

    @Test func returnOrNextTurnsTheEntryIntoAChip() throws {
        let model = try model()
        model.focusMoved(to: .to)
        model.setEntry(.to, "ada@example.com")
        // Return and Next both run the sheet's `moveToNextField`, which moves the cursor on.
        model.focusMoved(to: model.nextField(after: .to))
        #expect(chips(model) == ["ada@example.com"])
        #expect(model.list(.to).entry.isEmpty)
    }

    @Test func leavingTheFieldTurnsTheEntryIntoAChip() throws {
        let model = try model()
        model.toggleCopyFields()
        model.focusMoved(to: .cc)
        model.setEntry(.cc, "cleo@example.com")
        model.focusMoved(to: nil)
        #expect(chips(model, .cc) == ["cleo@example.com"])
        #expect(model.list(.cc).entry.isEmpty)
    }

    // MARK: Criterion 2: names

    @Test func aChipShowsTheKnownNameAndOtherwiseItsAddress() async throws {
        let model = try model(suggest: { $0 == "maya@example.com" ? [Self.mayaChen] : [] })
        model.to = "maya@example.com, bruno@example.com, "
        #expect(try await settle { model.name(for: "maya@example.com") != nil })
        let list = model.list(.to)
        #expect(model.chipLabel(list.chips[0]) == "Maya Chen")
        #expect(model.chipLabel(list.chips[1]) == "bruno@example.com")
    }

    /// Two Maya Chens in the sheet, one in To and one in Cc, each show their address; one alone shows the name.
    @Test func twoChipsWithOneNameShowTheirAddresses() async throws {
        let model = try model(suggest: { text in
            text == "may" ? [Self.mayaChen, Self.studioMaya] : []
        })
        model.focusMoved(to: .to)
        model.setEntry(.to, "may")
        #expect(try await settle { !model.suggestions.isEmpty })
        model.pick(Self.mayaChen)
        #expect(model.chipLabel(model.list(.to).chips[0]) == "Maya Chen")
        model.toggleCopyFields()
        model.focusMoved(to: .cc)
        model.setEntry(.cc, "may")
        #expect(try await settle { model.suggestionsField == .cc })
        model.pick(Self.studioMaya)
        #expect(model.chipLabel(model.list(.to).chips[0]) == "maya@example.com")
        #expect(model.chipLabel(model.list(.cc).chips[0]) == "mchen@studio.example.com")
    }

    @Test func aChipThatIsNotAnAddressShowsItsTextAsTyped() throws {
        let model = try model()
        model.to = "Dev Ops, "
        let list = model.list(.to)
        #expect(list.chips.map(\.text) == ["Dev", "Ops"])
        #expect(list.chips.allSatisfy { !$0.isAddress })
        #expect(model.chipLabel(list.chips[0]) == "Dev")
    }

    // MARK: Criterion 3: removing and editing

    @Test func backspaceInTheEmptyEntrySelectsThenRemovesTheLastChip() throws {
        let model = try model()
        model.subject = "Weekend plans"
        model.body = "Hi Maya,"
        model.focusMoved(to: .to)
        model.setEntry(.to, "ada@example.com, bruno@example.com, ")
        model.backspaceInEmptyEntry(.to)
        #expect(model.selectedChip == model.list(.to).chips[1].id)
        #expect(chips(model) == ["ada@example.com", "bruno@example.com"])
        model.backspaceInEmptyEntry(.to)
        #expect(chips(model) == ["ada@example.com"])
        #expect(model.selectedChip == nil)
        model.backspaceInEmptyEntry(.to)
        model.backspaceInEmptyEntry(.to)
        #expect(chips(model).isEmpty)
        model.backspaceInEmptyEntry(.to)
        #expect(chips(model).isEmpty && model.selectedChip == nil)
        #expect(model.subject == "Weekend plans" && model.body == "Hi Maya,")
    }

    @Test func typingTakesTheSelectionAway() throws {
        let model = try model()
        model.focusMoved(to: .to)
        model.setEntry(.to, "ada@example.com, ")
        model.backspaceInEmptyEntry(.to)
        #expect(model.selectedChip != nil)
        model.setEntry(.to, "b")
        #expect(model.selectedChip == nil)
        #expect(chips(model) == ["ada@example.com"])
    }

    @Test func theRemoveActionRemovesThatChip() throws {
        let model = try model()
        model.to = "ada@example.com, bruno@example.com, cleo@example.com, "
        model.removeChip(.to, model.list(.to).chips[1].id)
        #expect(chips(model) == ["ada@example.com", "cleo@example.com"])
        #expect(model.to == "ada@example.com, cleo@example.com")
    }

    @Test func aSecondTapEditsTheChipAtItsPlace() throws {
        let model = try model()
        model.subject = "Weekend plans"
        model.body = "Hi Maya,"
        model.focusMoved(to: .to)
        model.setEntry(.to, "ada@example.com, maya@example.com, bruno@example.com, ")
        let maya = model.list(.to).chips[1].id
        model.tapChip(.to, maya)
        #expect(model.selectedChip == maya)
        #expect(chips(model).count == 3)
        model.tapChip(.to, maya)
        #expect(model.selectedChip == nil)
        #expect(chips(model) == ["ada@example.com", "bruno@example.com"])
        #expect(model.list(.to).entry == "maya@example.com")
        #expect(model.list(.to).entryIndex == 1, "The edited chip's text isn't at its place")
        #expect(model.to == "ada@example.com, maya@example.com, bruno@example.com")
        model.setEntry(.to, "maya.chen@example.com")
        model.focusMoved(to: .subject)
        #expect(chips(model) == ["ada@example.com", "maya.chen@example.com", "bruno@example.com"])
        #expect(model.subject == "Weekend plans" && model.body == "Hi Maya,")
    }

    @Test func editingAChipWhileTypingKeepsWhatWasTyped() throws {
        let model = try model()
        model.focusMoved(to: .to)
        model.setEntry(.to, "ada@example.com, cleo")
        let ada = model.list(.to).chips[0].id
        model.tapChip(.to, ada)
        model.tapChip(.to, ada)
        #expect(chips(model) == ["cleo"])
        #expect(model.list(.to).entry == "ada@example.com")
        #expect(model.list(.to).entryIndex == 0)
        #expect(model.to == "ada@example.com, cleo")
    }

    @Test func leavingTheFieldTakesItsSelectionAway() throws {
        let model = try model()
        model.focusMoved(to: .to)
        model.setEntry(.to, "ada@example.com, ")
        model.backspaceInEmptyEntry(.to)
        model.focusMoved(to: .subject)
        #expect(model.selectedChip == nil)
    }

    // MARK: Criterion 4: invalid text

    @Test func anInvalidChipKeepsSendOffUntilCorrectedOrRemoved() throws {
        let model = try model()
        model.subject = "Lunch"
        model.focusMoved(to: .to)
        model.setEntry(.to, "ada@example.com, cleo, ")
        model.focusMoved(to: .body)
        #expect(chips(model) == ["ada@example.com", "cleo"])
        #expect(model.invalidRecipients(.to) == ["cleo"])
        #expect(!model.canSend)
        #expect(!model.toIsCollapsed, "To collapsed with an invalid chip")

        // Corrected: a tap, a second tap, and the text fixed.
        let cleo = model.list(.to).chips[1].id
        model.focusMoved(to: .to)
        model.tapChip(.to, cleo)
        model.tapChip(.to, cleo)
        model.setEntry(.to, "cleo@example.com")
        model.focusMoved(to: .body)
        #expect(model.canSend)

        // Removed.
        model.toggleCopyFields()
        model.focusMoved(to: .bcc)
        model.setEntry(.bcc, "Dev ")
        model.focusMoved(to: .body)
        #expect(!model.canSend)
        #expect(model.staysWithoutCursor(.bcc), "Bcc with an invalid chip hid")
        model.removeChip(.bcc, model.list(.bcc).chips[0].id)
        #expect(model.canSend)
    }

    // MARK: Criterion 5: the kept draft

    /// A draft file as compose wrote it before chips, with an invalid entry and a half-typed one, opens with every
    /// entry a chip, keeps the same text, and reads the same once kept again and opened after a relaunch.
    @Test func aDraftWrittenBeforeChipsOpensWithItsRecipientsAsChips() throws {
        let drafts = DraftStore.temporary()
        let json = """
            {"id":"5C3E2F0A-8B1D-4C55-9A7E-2D4F6B8A1C3E","from":"sam@example.com",\
            "to":"ada@example.com, bruno@example.com;cleo","cc":"dev@example.com","bcc":"",\
            "subject":"Lunch on Friday","body":"Are we still on?","unconfirmed":false}
            """
        try Data(json.utf8).write(to: drafts.url)
        let kept = try #require(drafts.load())
        let model = try model(draft: kept, drafts: drafts)
        #expect(chips(model) == ["ada@example.com", "bruno@example.com", "cleo"])
        #expect(model.list(.to).entry.isEmpty)
        #expect(!model.list(.to).chips[2].isAddress)
        #expect(chips(model, .cc) == ["dev@example.com"])
        #expect(model.invalidRecipients(.to) == ["cleo"])

        // A change keeps the draft, as text; a relaunch opens it the same.
        model.subject = "Lunch on Saturday"
        let rewritten = try #require(drafts.load())
        #expect(rewritten.to == "ada@example.com, bruno@example.com, cleo")
        #expect(rewritten.cc == "dev@example.com")
        let reopened = try self.model(draft: rewritten, drafts: drafts)
        #expect(chips(reopened) == chips(model))
        #expect(chips(reopened, .cc) == ["dev@example.com"])
        #expect(reopened.to == model.to)
    }

    @Test func aReplyAndAForwardOpenWithChips() throws {
        let reply = Draft(id: UUID(), to: "ada@example.com", cc: "bruno@example.com, cleo@example.com", kind: .replyAll)
        let model = try model(prefilled: reply)
        #expect(chips(model) == ["ada@example.com"])
        #expect(chips(model, .cc) == ["bruno@example.com", "cleo@example.com"])
        #expect(!model.hasContent, "The reply as it opened counts as written")
        let forward = try self.model(prefilled: Draft(id: UUID(), subject: "Fwd: Lunch", kind: .forward))
        #expect(chips(forward).isEmpty && forward.list(.to).entry.isEmpty)
    }

    @Test func aSendCarriesExactlyTheChipsAddressesInOrder() async throws {
        let sender = FakeMailSender()
        let model = try model(sender: sender)
        model.subject = "Lunch"
        model.focusMoved(to: .to)
        model.setEntry(.to, "cleo@example.com, ada@example.com, bruno@example.com, ")
        model.removeChip(.to, model.list(.to).chips[1].id)
        model.setEntry(.to, "dev@example.com")
        model.focusMoved(to: .body)
        await model.send()
        let sent = try #require(sender.sent.first)
        #expect(sent.mail.to.map(\.address) == ["cleo@example.com", "bruno@example.com", "dev@example.com"])
    }

    // MARK: RecipientList

    @Test func theListReadsTextAsAFieldShowsIt() {
        let list = RecipientList(text: "ada@example.com,  bruno@example.com; cleo")
        #expect(list.chips.map(\.text) == ["ada@example.com", "bruno@example.com"])
        #expect(list.entry == "cleo")
        #expect(list.text == "ada@example.com, bruno@example.com, cleo")
        #expect(RecipientList(text: "").text.isEmpty)
        #expect(RecipientList(text: " , ").committed().chips.isEmpty)
        #expect(list.committed().chips.map(\.text) == ["ada@example.com", "bruno@example.com", "cleo"])
    }

    // MARK: Criterion 6: the chip field

    /// The chips wrap onto more lines when they don't fit one, and every chip stays within the field's width.
    @Test func theChipsWrapWithinTheFieldsWidth() throws {
        let flow = RecipientFlow(spacing: 6)
        let sizes = [CGSize(width: 150, height: 28), CGSize(width: 150, height: 28), CGSize(width: 500, height: 28)]
        let frames = flow.frames(sizes: sizes, entry: nil, width: 320)
        #expect(frames[0].minY == frames[1].minY, "Two chips that fit one line don't share it")
        #expect(frames[2].minY > frames[1].maxY, "A chip that doesn't fit stayed on the line")
        #expect(frames.allSatisfy { $0.maxX <= 320 }, "A chip is wider than the field")
    }

    @Test func theEntryTakesTheRestOfItsLineOrALineOfItsOwn() throws {
        let flow = RecipientFlow(spacing: 6)
        let chip = CGSize(width: 150, height: 28)
        let roomy = flow.frames(sizes: [chip, CGSize(width: 10, height: 22)], entry: 1, width: 320)
        #expect(roomy[1].minY < roomy[0].maxY && roomy[1].maxX == 320)
        let tight = flow.frames(sizes: [CGSize(width: 280, height: 28), CGSize(width: 10, height: 22)], entry: 1,
                                width: 320)
        #expect(tight[1].minY > tight[0].maxY && tight[1].width == 320)
        // A long entry measured on one line at the field's width wraps onto two in the rest of a chip's line.
        let wrapped = flow.frames(sizes: [chip, CGSize(width: 300, height: 22)], entry: 1, width: 320) {
            $0 < 300 ? 44 : 22
        }
        #expect(wrapped[1].minY < wrapped[0].maxY && wrapped[1].width == 164 && wrapped[1].height == 44)
    }

    /// The field renders with chips of every kind, a selected one too, at Accessibility Large and the default size.
    /// A long address's chip stays one line at the default size, and wraps rather than being cut at Accessibility Large.
    @Test(arguments: [DynamicTypeSize.large, .accessibility3])
    func theChipFieldRenders(_ size: DynamicTypeSize) throws {
        let short = try height(of: "a@example.com", size), long = try height(of: "spring.fair.team@example.com", size)
        #expect(size.isAccessibilitySize ? long > short : long == short, "\(size): \(short) and \(long) pt")
        let model = try model()
        model.focusMoved(to: .to)
        model.setEntry(.to, "ada@example.com, a.very.long.address.for.the.spring.fair@studio.example.com, cleo, ")
        model.backspaceInEmptyEntry(.to)
        try render(
            RecipientChipField(model: model, field: .to, name: "To") { _ in } entry: { TextField("To", text: .constant("")) }
                .environment(\.dynamicTypeSize, size))
        try render(ComposeView(model: model, onClose: {}).environment(\.dynamicTypeSize, size))
    }

    /// A wrapped address shows no hyphen it doesn't have: at a width that fits `mchen@studio.exam-`, the chip draws
    /// `mchen@studio.exam` over `ple.com` (at an accessibility size an address chip breaks between letters). This
    /// renders the chip itself, so it fails if `chipView` shows its label without `shown(_:)`, where the text system
    /// adds a hyphen at the break.
    @Test func aWrappedAddressShowsNoHyphenItDoesntHave() throws {
        let address = "mchen@studio.example.com"
        func image(_ view: some View, width: CGFloat) throws -> Data {
            try #require(ImageRenderer(content: view.frame(width: width, height: 200, alignment: .topLeading)
                .environment(\.dynamicTypeSize, .accessibility3)).uiImage?.pngData())
        }
        let probe = try #require(ImageRenderer(content: Text("mchen@studio.exam-").fixedSize()
            .environment(\.dynamicTypeSize, .accessibility3)).uiImage)
        // The chip's text area is the probe's width plus a little; its padding adds 16.
        let width = probe.size.width + 2 + 16
        let model = try model()
        model.setEntry(.to, "\(address), ")
        #expect(chips(model) == [address])
        let chip = try image(
            RecipientChipField(model: model, field: .to, name: "To") { _ in } entry: { EmptyView() }, width: width)
        let reference = try image(Button {} label: {
            Text("mchen@\u{200B}studio.\u{200B}exam\nple.com").foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
                .contentShape(RoundedRectangle(cornerRadius: 12))
        }.buttonStyle(.plain).redactedMail(), width: width)
        #expect(chip == reference)
        // Without letter breaks (a name, or a label that isn't the chip's text), `shown(_:)` still breaks after the
        // `.`: at that width the text draws as `mchen@studio.` over `example.com`, not `mchen@studio.exam-`.
        let probeWidth = probe.size.width + 2
        let shown = try image(Text(RecipientChipField<EmptyView>.shown(address)), width: probeWidth)
        #expect(shown == (try image(Text("mchen@studio.\nexample.com"), width: probeWidth)))
    }

    /// At Accessibility 5 a part too long for one line breaks between letters with no hyphen: the chip draws as
    /// the same text with a break allowed after every letter, which the text system never hyphenates (PILLAR-253).
    /// The stored text stays the plain address.
    @Test func aLongAddressPartBreaksBetweenLettersWithNoHyphen() throws {
        let address = "customerservice@example.com"
        let model = try model()
        model.setEntry(.to, "\(address), ")
        #expect(chips(model) == [address])
        func image(_ view: some View) throws -> Data {
            try #require(ImageRenderer(content: view.frame(width: 200, height: 400, alignment: .topLeading)
                .environment(\.dynamicTypeSize, .accessibility5)).uiImage?.pngData())
        }
        let chip = try image(RecipientChipField(model: model, field: .to, name: "To") { _ in } entry: { EmptyView() })
        let letters = address.map(String.init).joined(separator: "\u{200B}")
        let reference = try image(Button {} label: {
            Text(letters).foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
                .contentShape(RoundedRectangle(cornerRadius: 12))
        }.buttonStyle(.plain).redactedMail())
        #expect(chip == reference)
    }

    /// A name chip breaks at its space at Accessibility 5, not between letters: only an address chip gets letter breaks.
    @Test func aLongNameBreaksAtItsSpace() async throws {
        let person = RecipientSuggestion(name: "Alexandra Montgomery", address: "alexandra@example.com")
        let model = try model(suggest: { $0 == "alex" ? [person] : [] })
        model.focusMoved(to: .to)
        model.setEntry(.to, "alex")
        #expect(try await settle { !model.suggestions.isEmpty })
        model.pick(person)
        #expect(model.chipLabel(model.list(.to).chips[0]) == "Alexandra Montgomery")
        func image(_ view: some View) throws -> Data {
            try #require(ImageRenderer(content: view.frame(width: 200, height: 400, alignment: .topLeading)
                .environment(\.dynamicTypeSize, .accessibility5)).uiImage?.pngData())
        }
        let chip = try image(RecipientChipField(model: model, field: .to, name: "To") { _ in } entry: { EmptyView() })
        let reference = try image(Button {} label: {
            Text("Alexandra Montgomery").foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
                .contentShape(RoundedRectangle(cornerRadius: 12))
        }.buttonStyle(.plain).redactedMail())
        #expect(chip == reference)
    }

    /// The height of a 350-pt field holding one chip of `address`.
    private func height(of address: String, _ size: DynamicTypeSize) throws -> CGFloat {
        let model = try model()
        model.setEntry(.to, "\(address), ")
        let field = RecipientChipField(model: model, field: .to, name: "To") { _ in } entry: { EmptyView() }
        return try #require(ImageRenderer(content: field.frame(width: 350).environment(\.dynamicTypeSize, size)).uiImage)
            .size.height
    }
}
