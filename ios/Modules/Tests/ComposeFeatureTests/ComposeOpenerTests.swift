import Foundation
import PillarContacts
import PillarStore
import PillarSync
import Testing
@testable import ComposeFeature

extension ComposeOpener {
    /// An opener on a mail that never ends, with a draft file of its own.
    convenience init(
        store: MailStore, sender: any MailSender = FakeMailSender(), drafts: DraftStore = .temporary(),
        contacts: (any ContactsProviding)? = nil
    ) {
        self.init(
            store: store, sender: sender, drafts: drafts, attachments: FakeAttachmentCache(), contacts: contacts,
            installHooks: { _, _ in })
    }
}

/// What the hooks `ComposeOpener` gives its mail do. The tests of the same name in `ios/PillarTests` have the app's
/// mail call them, at sign-out.
@MainActor
struct ComposeOpenerTests {
    /// A link to a mail for Bruno.
    private func bruno() throws -> MailtoLink {
        let url = try #require(URL(string: "mailto:bruno@example.com"))
        return try #require(MailtoLink(url))
    }

    /// `close` closes the sheet's model, so it keeps nothing more, and leaves the link. `forgetLink` forgets the link and
    /// leaves the model open. Neither touches the kept draft, which is the mail's to erase.
    @Test func eachHookEndsItsOwnPartOfCompose() throws {
        var hooks: (close: @MainActor () -> Void, forgetLink: @MainActor () -> Void)?
        let drafts = DraftStore.temporary()
        defer { drafts.delete() }
        let opener = ComposeOpener(
            store: try ComposeFixture.store(), sender: FakeMailSender(), drafts: drafts,
            attachments: FakeAttachmentCache(), contacts: nil, installHooks: { hooks = ($0, $1) })
        let mail = try #require(hooks)
        let link = try bruno()
        let compose = opener.compose(nil)
        compose.to = "ada@example.com"

        opener.open(link)
        mail.forgetLink()
        #expect(opener.pendingMailto == nil)
        #expect(!compose.isClosed)

        opener.open(link)
        mail.close()
        #expect(compose.isClosed)
        #expect(opener.pendingMailto == link)
        compose.to = "cleo@example.com"
        #expect(drafts.load()?.to == "ada@example.com")
    }

    /// `close` reaches the sheet whichever way it opened.
    @Test func theMailsEndClosesASheetHoweverItOpened() throws {
        let store = try ComposeFixture.store()
        let original = ThreadMessage(message: Message(
            id: "m1", threadID: "t1", internalDate: .now, labelIDs: ["INBOX"], snippet: "",
            headers: MessageHeaders(subject: "Spring fair", from: EmailAddress(address: "ada@example.com"))), bodyParts: [])
        let link = try bruno()
        let opens: [(String, (ComposeOpener) throws -> ComposeModel)] = [
            ("New Mail", { $0.compose(nil) }),
            ("a kept draft", { $0.compose(Draft(id: UUID(), to: "cleo@example.com")) }),
            ("Reply", { $0.reply(.reply, to: original) }),
            ("a link", { $0.compose(link) }),
            ("Continue Draft", { DraftOffer(reply: nil).continueDraft(with: $0) }),
            ("Discard Draft", { try DraftOffer(reply: (.forward, original)).discardDraft(with: $0) }),
        ]
        for (name, open) in opens {
            var close: (@MainActor () -> Void)?
            let opener = ComposeOpener(
                store: store, sender: FakeMailSender(), drafts: .temporary(), attachments: FakeAttachmentCache(),
                contacts: nil, installHooks: { hook, _ in close = hook })
            let compose = try open(opener)
            #expect(!compose.isClosed, "\(name) opened closed")
            let end = try #require(close)
            end()
            #expect(compose.isClosed, "\(name) stayed open")
        }
    }
}
