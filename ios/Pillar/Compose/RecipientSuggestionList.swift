import PillarStore
import SwiftUI

/// The people matching a recipient field's current entry, under that field's row in the compose sheet, as the
/// mockup's "Find a recipient" draws them: a circle with the person's initials, the name, and the full address under
/// it, so two people with one name can be told apart. A person with no name shows the address first, with an initial
/// from it. Each row is one button, and mail in a bug report's screenshot (`redactedMail()`). While Contacts access
/// was never asked, the list ends with a "Suggest from Contacts" row, whose tap asks (decision 0105).
struct RecipientSuggestionList: View {
    let suggestions: [RecipientSuggestion]
    /// The rows' inset from the sheet's edges, as the sheet's other rows have.
    var margin: CGFloat = 16
    /// Whether the list ends with the "Suggest from Contacts" row.
    var offersContacts = false
    /// A tap on "Suggest from Contacts".
    var askForContacts: () -> Void = {}
    let pick: (RecipientSuggestion) -> Void
    /// The circle's size, which grows with the text size.
    @ScaledMetric(relativeTo: .body) private var circle = 40

    /// Accessibility identifiers the UI tests find these by.
    enum ID {
        static let list = "compose-suggestions"
        static func row(_ index: Int) -> String { "compose-suggestion-\(index)" }
        static let contacts = "compose-suggest-contacts"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element.address) { index, suggestion in
                Button { pick(suggestion) } label: { row(suggestion) }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Self.accessibilityLabel(suggestion))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier(ID.row(index))
                    .redactedMail()
                Divider()
                    .padding(.horizontal, margin)
            }
            if offersContacts {
                Button(action: askForContacts) { contactsRow }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(ID.contacts)
                Divider()
                    .padding(.horizontal, margin)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(ID.list)
    }

    /// The row that asks for Contacts: no mail, so not redacted.
    private var contactsRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "person.crop.circle")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: circle, height: circle)
                .accessibilityHidden(true)
            Text("Suggest from Contacts")
                .font(.body)
                .foregroundStyle(Color.accentColor)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, margin)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private func row(_ suggestion: RecipientSuggestion) -> some View {
        let lines = Self.lines(suggestion)
        return HStack(spacing: 12) {
            Text(Self.initials(suggestion))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.textPrimary)
                .frame(width: circle, height: circle)
                .background(Circle().fill(Color.accentColor.opacity(0.2)))
            VStack(alignment: .leading, spacing: 2) {
                Text(lines.first)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                if let second = lines.second {
                    Text(second)
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, margin)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    /// The row's two lines: the name over the address, or the address alone for a person with no name.
    static func lines(_ suggestion: RecipientSuggestion) -> (first: String, second: String?) {
        let name = suggestion.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? (suggestion.address, nil) : (name, suggestion.address)
    }

    /// What VoiceOver reads for a row: the name, then the address.
    static func accessibilityLabel(_ suggestion: RecipientSuggestion) -> String {
        let lines = lines(suggestion)
        return [lines.first, lines.second].compactMap(\.self).joined(separator: ", ")
    }

    /// The circle's letters: the first letters of the name's first and last words, or of a one-word name its first,
    /// or with no name the address's first letter, upper case.
    static func initials(_ suggestion: RecipientSuggestion) -> String {
        let words = suggestion.name.split(whereSeparator: { $0.isWhitespace })
        let letters = switch words.count {
        case 0: suggestion.address.first.map { [$0] } ?? []
        case 1: [words[0].first!]
        default: [words[0].first!, words[words.count - 1].first!]
        }
        return String(letters).uppercased()
    }
}
