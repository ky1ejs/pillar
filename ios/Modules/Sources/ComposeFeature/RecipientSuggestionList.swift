import PillarAvatars
import PillarStore
import PillarUI
import SwiftUI

/// The people matching a recipient field's current entry, under that field's row in the compose sheet, as the
/// mockup's "Find a recipient" draws them: the person's avatar, the name, and the full address under it, so two people
/// with one name can be told apart. A person with no name shows the address first. The avatar only reads what the phone
/// holds, and starts no request (decision 0136). Each row is one button, and mail in a bug report's screenshot (`redactedMail()`). While Contacts access
/// was never asked, the list ends with a "Suggest from Contacts" row, whose tap asks (decision 0105).
public struct RecipientSuggestionList: View {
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

    public init(
        suggestions: [RecipientSuggestion], margin: CGFloat = 16, offersContacts: Bool = false,
        askForContacts: @escaping () -> Void = {}, pick: @escaping (RecipientSuggestion) -> Void
    ) {
        self.suggestions = suggestions
        self.margin = margin
        self.offersContacts = offersContacts
        self.askForContacts = askForContacts
        self.pick = pick
    }

    /// Accessibility identifiers the UI tests find these by.
    enum ID {
        static let list = "compose-suggestions"
        static func row(_ index: Int) -> String { "compose-suggestion-\(index)" }
        static let contacts = "compose-suggest-contacts"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element.address) { index, suggestion in
                Button { pick(suggestion) } label: { row(suggestion) }
                    .buttonStyle(.plain)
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
            AvatarView(
                sender: EmailAddress(name: suggestion.name, address: suggestion.address), isRecipient: true,
                diameter: circle)
                .frame(width: circle, height: circle)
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
}
