import ComposeFeature
import Foundation
import PillarAvatars
import PillarStore
import PillarSync
import PillarUI
import SwiftUI
import Testing
@testable import Pillar

/// The chips of a recipient field (`RecipientChipField`, PILLAR-208) at the iPhone's text sizes. Made-up people on
/// example.com. The flow's layout is tested in `ComposeFeatureTests`.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct RecipientChipFieldTests {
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
        // The chip's text area is the probe's width plus a little; the avatar and the padding come on top.
        let width = probe.size.width + 2 + ReferenceChip<Text>.around(.accessibility3)
        let model = ComposeOpener.newMail(on: try ComposeFixture.store())
        model.setEntry(.to, "\(address), ")
        #expect(model.list(.to).chips.map(\.text) == [address])
        let chip = try image(
            RecipientChipField(model: model, field: .to, name: "To") { _ in } entry: { EmptyView() }, width: width)
        let reference = try image(
            ReferenceChip(address: address, size: .accessibility3) {
                Text("mchen@\u{200B}studio.\u{200B}exam\nple.com")
            }, width: width)
        #expect(chip == reference)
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
            try #require(ImageRenderer(content: view.frame(width: 270, height: 400, alignment: .topLeading)
                .environment(\.dynamicTypeSize, .accessibility5)).uiImage?.pngData())
        }
        let chip = try image(RecipientChipField(model: model, field: .to, name: "To") { _ in } entry: { EmptyView() })
        let letters = address.map(String.init).joined(separator: "\u{200B}")
        let reference = try image(ReferenceChip(address: address, size: .accessibility5) { Text(letters) })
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
            try #require(ImageRenderer(content: view.frame(width: 270, height: 400, alignment: .topLeading)
                .environment(\.dynamicTypeSize, .accessibility5)).uiImage?.pngData())
        }
        let chip = try image(RecipientChipField(model: model, field: .to, name: "To") { _ in } entry: { EmptyView() })
        let reference = try image(ReferenceChip(name: person.name, address: person.address, size: .accessibility5) {
            Text(person.name)
        })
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

/// An address's chip at an accessibility text size, built without the field's own layout: the avatar as tall as one
/// line, 2 points from the chip's edges, then the label 4 points after it.
private struct ReferenceChip<Label: View>: View {
    var name = ""
    let address: String
    let size: DynamicTypeSize
    @ViewBuilder let label: Label

    /// The width of everything in the chip but its label: the avatar, the space after it, and the padding.
    static func around(_ size: DynamicTypeSize) -> CGFloat { 2 + chipLineHeight(size) + 4 + 8 }

    var body: some View {
        let line = chipLineHeight(size)
        HStack(alignment: .top, spacing: 4) {
            AvatarView(sender: EmailAddress(name: name, address: address), isRecipient: true, diameter: line)
                .frame(width: line, height: line)
            label.foregroundStyle(Theme.textPrimary)
        }
        .padding(.leading, 2).padding(.trailing, 8).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
    }
}

/// The height of one line of a chip's text at `size`, in points.
@MainActor
func chipLineHeight(_ size: DynamicTypeSize) -> CGFloat {
    var height: CGFloat = 0
    ImageRenderer(content: Text("ada@example.com").fixedSize().environment(\.dynamicTypeSize, size))
        .render { drawn, _ in height = drawn.height }
    return height
}
