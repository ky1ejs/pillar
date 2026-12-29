import ComposeFeature
import Foundation
import PillarStore
import PillarSync
import PillarUI
import SwiftUI
import Testing
@testable import Pillar

/// The layout of the chips in a recipient field (`RecipientChipField`, PILLAR-208). Made-up people on example.com.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct RecipientChipFieldTests {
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
        let model = ComposeOpener.newMail(on: try ComposeFixture.store())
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
        let model = ComposeOpener.newMail(on: try ComposeFixture.store())
        model.setEntry(.to, "\(address), ")
        #expect(model.list(.to).chips.map(\.text) == [address])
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
        let model = ComposeOpener.newMail(on: try ComposeFixture.store())
        model.setEntry(.to, "\(address), ")
        #expect(model.list(.to).chips.map(\.text) == [address])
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
        let person = EmailAddress(name: "Alexandra Montgomery", address: "alexandra@example.com")
        let store = try ComposeFixture.store()
        try store.apply(SyncBatch(messages: [Message(
            id: "m1", threadID: "t1", internalDate: .now, labelIDs: ["INBOX"], snippet: "",
            headers: MessageHeaders(subject: "Lunch", from: person))]))
        let model = ComposeOpener.newMail(on: store)
        model.focusMoved(to: .to)
        model.setEntry(.to, "alex")
        for _ in 0..<200 where model.suggestions.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        model.pick(try #require(model.suggestions.first))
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
        let model = ComposeOpener.newMail(on: try ComposeFixture.store())
        model.setEntry(.to, "\(address), ")
        let field = RecipientChipField(model: model, field: .to, name: "To") { _ in } entry: { EmptyView() }
        return try #require(ImageRenderer(content: field.frame(width: 350).environment(\.dynamicTypeSize, size)).uiImage)
            .size.height
    }
}
