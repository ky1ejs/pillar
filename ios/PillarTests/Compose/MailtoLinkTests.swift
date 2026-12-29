import Foundation
import MailFeature
import PillarContacts
import PillarStore
import PillarSync
import Testing
@testable import Pillar

@MainActor
struct MailtoLinkTests {
    private func parse(_ text: String) throws -> MailtoLink {
        let url = try #require(URL(string: text))
        return try #require(MailtoLink(url))
    }

    @Test func readsEveryField() throws {
        let link = try parse(
            "MAILTO:ada@example.com,bruno@example.com?to=cleo@example.com&CC=dev@example.com&bcc=eve@example.com"
                + "&subject=Caf%C3%A9%20%26%20cake&body=One%0D%0ATwo%3D2")
        #expect(ComposeModel.entries(link.to) == ["ada@example.com", "bruno@example.com", "cleo@example.com"])
        #expect(link.cc == "dev@example.com")
        #expect(link.bcc == "eve@example.com")
        #expect(link.subject == "Café & cake")
        #expect(link.body == "One\nTwo=2")
    }

    @Test func aPlusStaysAPlus() throws {
        let link = try parse("mailto:ada+news@example.com?subject=1+1")
        #expect(link.to == "ada+news@example.com")
        #expect(link.subject == "1+1")
    }

    @Test func aSubjectCantStartAnotherHeader() throws {
        #expect(try parse("mailto:?subject=Hi%0D%0ABcc:%20eve@example.com").subject == "Hi Bcc: eve@example.com")
    }

    @Test func aSubjectKeepsItsJoiners() throws {
        let subject = "\u{1F469}\u{200D}\u{1F4BB} \u{645}\u{6CC}\u{200C}\u{62E}\u{648}\u{627}\u{647}\u{645}"
        let encoded = try #require(subject.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let read = try parse("mailto:?subject=\(encoded)").subject
        #expect(Array(read.unicodeScalars) == Array(subject.unicodeScalars))
    }

    @Test func fieldsALinkMayNotSetAreDropped() throws {
        let draft = try parse("mailto:ada@example.com?from=eve@example.com&attach=/etc/hosts&in-reply-to=%3Ca@b%3E").draft
        #expect(draft == Draft(id: draft.id, to: "ada@example.com"))
    }

    @Test func otherLinksAreNotMail() throws {
        for text in ["https://example.com", "com.googleusercontent.apps.1234-abcd:/oauth2redirect?code=x"] {
            let url = try #require(URL(string: text))
            #expect(MailtoLink(url) == nil)
        }
    }

    @Test func aBareLinkIsAnEmptyMail() throws {
        #expect(try parse("mailto:").draft.isEmpty)
    }

    /// The link's mail isn't kept until it is changed, and Discard Draft on a kept draft opens the link's mail.
    @Test func aLinkReplacesTheKeptDraftOnlyOnDiscard() throws {
        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer())
        let opener = ComposeOpener(mail: mail)
        let kept = Draft(id: UUID(), to: "cleo@example.com", body: "Kept")
        mail.drafts.save(kept)
        let offer = DraftOffer(reply: nil, mailto: try parse("mailto:ada@example.com"))
        #expect(offer.continueDraft(with: opener).id == kept.id)

        let compose = try offer.discardDraft(with: opener)
        #expect(compose.to == "ada@example.com")
        #expect(compose.kind == nil)
        #expect(!compose.hasContent)
        #expect(mail.drafts.load() == nil)
        compose.body = "Hello"
        #expect(mail.drafts.load()?.to == "ada@example.com")
        #expect(compose.canStepAside)
    }

    /// A link's recipients open as chips, one per address, in order, an address it holds twice too (PILLAR-208).
    @Test func aLinksRecipientsAreChips() throws {
        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer())
        let compose = ComposeOpener(mail: mail).compose(try parse(
            "mailto:ada@example.com,bruno@example.com?cc=dev@example.com,dev@example.com&bcc=not-an-address"))
        #expect(compose.list(.to).chips.map(\.text) == ["ada@example.com", "bruno@example.com"])
        #expect(compose.list(.cc).chips.map(\.text) == ["dev@example.com", "dev@example.com"])
        #expect(compose.list(.bcc).chips.map(\.text) == ["not-an-address"])
        #expect(compose.list(.to).entry.isEmpty && compose.list(.to).entryIndex == 2)
    }

    /// A link's mail suggests recipients from Contacts, as any other mail does.
    @Test func aLinksMailHasContacts() throws {
        let mail = MailModel(
            store: try MailStore.inMemory(), syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(),
            sender: FakeMailSender(), drafts: .temporary(), contacts: FakeContacts(access: .allowed))
        #expect(ComposeOpener(mail: mail).compose(try parse("mailto:ada@example.com")).contactsAccess == .allowed)
    }

    @Test func theSameLinkAgainIsANewArrival() throws {
        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer())
        let opener = ComposeOpener(mail: mail)
        let link = try parse("mailto:ada@example.com")
        opener.open(link)
        opener.open(link)
        #expect(opener.mailtoArrivals == 2)
        #expect(opener.takePendingMailto() == link)
        #expect(opener.takePendingMailto() == nil)
    }

    @Test func signOutForgetsAWaitingLink() async throws {
        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer())
        let opener = ComposeOpener(mail: mail)
        opener.open(try parse("mailto:ada@example.com"))
        try await mail.eraseAll()
        #expect(opener.pendingMailto == nil)
    }
}
