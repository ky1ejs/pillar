import ComposeFeature
import Foundation
import PillarContacts
import PillarStore
import PillarSync

extension ComposeOpener {
    /// A new mail on `store`, with no mail whose end would close it.
    static func newMail(
        on store: MailStore, sender: any MailSender = FakeMailSender(), drafts: DraftStore = .temporary(),
        contacts: (any ContactsProviding)? = nil
    ) -> ComposeModel {
        ComposeOpener(
            store: store, sender: sender, drafts: drafts, attachments: FakeAttachmentCache(), contacts: contacts,
            installHooks: { _, _ in }
        ).compose(nil)
    }
}

/// A mail filled in by a test through what `ComposeFeature` gives the app, as the sheet does it.
extension ComposeModel {
    /// A recipient field's chips and entry, with a comma and a space between. Setting it types the text in place of
    /// them: what comes before its last separator turns into chips.
    var to: String {
        get { text(.to) }
        set { type(newValue, in: .to) }
    }
    var cc: String {
        get { text(.cc) }
        set { type(newValue, in: .cc) }
    }
    var bcc: String {
        get { text(.bcc) }
        set { type(newValue, in: .bcc) }
    }

    private func text(_ field: Field) -> String {
        let list = list(field)
        var all = list.chips.map(\.text)
        if !list.entry.isEmpty { all.insert(list.entry, at: list.entryIndex) }
        return all.joined(separator: ", ")
    }

    private func type(_ text: String, in field: Field) {
        for chip in list(field).chips { removeChip(field, chip.id) }
        setEntry(field, text)
    }

    /// Attaches a file that holds `data`, as the file importer hands one over.
    @discardableResult
    func attach(_ data: Data, filename: String) throws -> Bool {
        attachFile(at: try pickedFile(filename, data))
    }
}
