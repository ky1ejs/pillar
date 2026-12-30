import PillarAvatars
import PillarStore
import PillarUI
import SwiftUI

/// A recipient field's chips, one removable chip per recipient, with the entry being typed among them (PILLAR-208):
/// after the last chip, or at a chip's place while it is edited. The chips wrap onto as many lines as they need
/// (`RecipientFlow`). Each chip shows the person's name when the app knows one, and its address otherwise
/// (`ComposeModel.chipLabel(_:)`), after their avatar, which only reads what the phone holds and starts no request
/// (decision 0136); one that isn't an address shows its text as typed, in the error style and with no avatar. A tap
/// selects a chip and a second edits it; VoiceOver reads its address as its value and has a Remove action on it.
/// Every chip is mail in a bug report's screenshot (`redactedMail()`).
public struct RecipientChipField<Entry: View>: View {
    let model: ComposeModel
    let field: ComposeModel.Field
    /// The field's name, such as "To", for the chips' identifiers.
    let name: String
    /// A tap on a chip, which also puts the cursor in the field.
    let tap: (RecipientChip.ID) -> Void
    /// The text entry, which the field places among its chips.
    @ViewBuilder let entry: () -> Entry
    /// At accessibility sizes a chip's label wraps onto more lines rather than cutting the address.
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(
        model: ComposeModel, field: ComposeModel.Field, name: String, tap: @escaping (RecipientChip.ID) -> Void,
        @ViewBuilder entry: @escaping () -> Entry
    ) {
        self.model = model
        self.field = field
        self.name = name
        self.tap = tap
        self.entry = entry
    }

    /// Accessibility identifiers the UI tests find these by.
    enum ID {
        static func chip(_ field: String, _ index: Int) -> String { "compose-\(field)-chip-\(index)" }
    }

    public var body: some View {
        let list = model.list(field)
        RecipientFlow(spacing: 6) {
            ForEach(Array(list.chips.prefix(list.entryIndex).enumerated()), id: \.element.id) { index, chip in
                chipView(chip, index: index)
            }
            entry()
                .layoutValue(key: RecipientFlow.IsEntry.self, value: true)
            ForEach(Array(list.chips.dropFirst(list.entryIndex).enumerated()), id: \.element.id) { offset, chip in
                chipView(chip, index: list.entryIndex + offset)
            }
        }
    }

    private func chipView(_ chip: RecipientChip, index: Int) -> some View {
        let selected = model.selectedChip == chip.id
        let label = model.chipLabel(chip)
        let foreground: Color = selected ? Theme.onTint : chip.isAddress ? Theme.textPrimary : Theme.error
        let fill: Color = selected
            ? Theme.tintFill : chip.isAddress ? Theme.surface : Theme.error.opacity(0.12)
        return Button { tap(chip.id) } label: {
            let shape = typeSize.isAccessibilitySize ? AnyShape(.rect(cornerRadius: 12)) : AnyShape(.capsule)
            let text = Text(
                Self.shown(label, breaksBetweenLetters: typeSize.isAccessibilitySize && chip.isAddress && label == chip.text))
            let lines = text
                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                .truncationMode(.middle)
                .foregroundStyle(foreground)
            Group {
                if chip.isAddress {
                    AvatarBeforeLabel {
                        lines
                        text.lineLimit(1).hidden()
                        // Its picture goes by the address, so it doesn't wait for the name.
                        AvatarView(
                            sender: EmailAddress(name: model.name(for: chip.text) ?? "", address: chip.text),
                            isRecipient: true, diameter: .infinity)
                    }
                    // As far from the chip's end as from its top, so the circle follows the capsule's curve.
                    .padding(.leading, 2)
                } else {
                    lines.padding(.leading, 8)
                }
            }
            .padding(.trailing, 8)
            .padding(.vertical, 2)
            .background(shape.fill(fill))
            .overlay {
                if !chip.isAddress { shape.stroke(Theme.error, lineWidth: 1) }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(chip.isAddress ? label : "Not an address: \(chip.text)")
        .accessibilityValue(chip.text)
        .accessibilityHint(selected ? "Edits this recipient" : "Selects this recipient")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Remove") { model.removeChip(field, chip.id) }
        .accessibilityIdentifier(ID.chip(name.lowercased(), index))
        .redactedMail()
    }

    /// `label` as a chip shows it, with a zero-width space after its `@` and each `.`: a wrapped address breaks
    /// there, rather than where the text system adds a hyphen the address doesn't have (`studio.exam-` / `ple.com`).
    /// With `breaksBetweenLetters`, for the sizes where a chip wraps, there is one between every two letters too: a
    /// part too long for a line, which is a few letters at the largest sizes, breaks between letters, again with no
    /// hyphen (`customerser-` / `vice@example.com`, PILLAR-253). A chip shows letter breaks only when it shows an
    /// address: a name keeps breaking at its spaces. Only the drawn text changes, never the address.
    static func shown(_ label: String, breaksBetweenLetters: Bool = false) -> String {
        let zws = "\u{200B}"
        let spaced = breaksBetweenLetters ? label.map(String.init).joined(separator: zws) : label
        return spaced.replacing("@", with: "@\(zws)").replacing(".", with: ".\(zws)")
    }
}

/// A chip's label with an avatar before it, as tall as one line of the label and level with its first, so the avatar
/// makes a chip of one line no taller at any text size.
private struct AvatarBeforeLabel: Layout {
    private static let spacing: CGFloat = 4

    /// `subviews` are the label, the label on one line, which is only measured (a name can have a line break in it), and
    /// the avatar.
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let indent = line(subviews) + Self.spacing
        let label = subviews[0].sizeThatFits(labelProposal(proposal, indent: indent))
        return CGSize(width: indent + label.width, height: label.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let line = line(subviews), indent = line + Self.spacing
        subviews[0].place(
            at: CGPoint(x: bounds.minX + indent, y: bounds.minY), proposal: labelProposal(proposal, indent: indent))
        subviews[1].place(at: bounds.origin, proposal: .zero)
        subviews[2].place(at: bounds.origin, proposal: ProposedViewSize(width: line, height: line))
    }

    private func labelProposal(_ proposal: ProposedViewSize, indent: CGFloat) -> ProposedViewSize {
        ProposedViewSize(width: proposal.width.map { max(0, $0 - indent) }, height: proposal.height)
    }

    private func line(_ subviews: Subviews) -> CGFloat { subviews[1].sizeThatFits(.unspecified).height }
}

/// Lays its views out in lines, left to right, wrapping onto a new line when the next doesn't fit. The entry
/// (`IsEntry`) takes the rest of its line, or a line of its own when less than `entryMinimum` is left; every other
/// view is no wider than the field.
struct RecipientFlow: Layout {
    var spacing: CGFloat
    /// The least room the entry keeps on a line with chips, enough to type a few letters.
    var entryMinimum: CGFloat = 80

    struct IsEntry: LayoutValueKey {
        static let defaultValue = false
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // A width to wrap at even when none is proposed, as an ideal size asks.
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 320
        let frames = place(subviews, width: width)
        let height = frames.map(\.maxY).max() ?? 0
        let used = frames.map(\.maxX).max() ?? 0
        return CGSize(width: proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? used, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = place(subviews, width: bounds.width)
        for (subview, frame) in zip(subviews, frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                proposal: ProposedViewSize(frame.size))
        }
    }

    /// Each view's frame, measured at the field's width, and the entry again at the width it gets.
    private func place(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
        let entry = subviews.firstIndex { $0[IsEntry.self] }
        return frames(sizes: sizes, entry: entry, width: width) { left in
            entry.map { subviews[$0].sizeThatFits(ProposedViewSize(width: left, height: nil)).height }
        }
    }

    /// The frames of views of `sizes`, line by line, each line as tall as its tallest view, with the views centred
    /// in it. No view is wider than `width`; the view at `entry` takes the rest of its line, or a line of its own, as
    /// tall as `entryHeight` says it is at that width.
    func frames(
        sizes: [CGSize], entry: Int?, width: CGFloat, entryHeight: (CGFloat) -> CGFloat? = { _ in nil }
    ) -> [CGRect] {
        var lines: [[(index: Int, size: CGSize)]] = [[]]
        var x: CGFloat = 0
        for (index, measured) in sizes.enumerated() {
            let lineIsEmpty = lines[lines.count - 1].isEmpty
            let left = width - x - (lineIsEmpty ? 0 : spacing)
            var size = CGSize(width: min(measured.width, width), height: measured.height)
            if index == entry { size.width = left >= entryMinimum || lineIsEmpty ? left : width }
            if !lineIsEmpty, size.width > left {
                lines.append([])
                x = 0
                if index == entry { size.width = width }
            }
            if index == entry, let height = entryHeight(size.width) { size.height = height }
            x += (lines[lines.count - 1].isEmpty ? 0 : spacing) + size.width
            lines[lines.count - 1].append((index, size))
        }
        var frames = Array(repeating: CGRect.zero, count: sizes.count)
        var y: CGFloat = 0
        for (number, line) in lines.enumerated() where !line.isEmpty {
            if number > 0 { y += spacing }
            let height = line.map(\.size.height).max() ?? 0
            var x: CGFloat = 0
            for item in line {
                frames[item.index] = CGRect(
                    x: x, y: y + (height - item.size.height) / 2, width: item.size.width, height: item.size.height)
                x += item.size.width + spacing
            }
            y += height
        }
        return frames
    }
}
