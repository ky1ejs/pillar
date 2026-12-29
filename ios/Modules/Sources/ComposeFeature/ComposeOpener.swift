import Observation
import PillarContacts
import PillarStore
import PillarSync

/// Opens compose: builds the model of each compose sheet, and holds the `mailto:` link still to open. Its mail's
/// sign-out reaches it through the hooks the init installs.
///
/// **An app builds one for each mail and shares it between its windows.** A second one replaces the first one's hooks,
/// and sign-out then leaves the sheet the first one opened as it is, so that sheet can keep a draft for the next
/// account. Only an assertion stops it (`MailModel.setComposeHooks`), and a Release build has none.
///
/// Sign-out closes the model made last and no other. That is enough for the iPhone's one sheet. An app that shows two
/// composes at once has to make this keep each open model first.
@Observable @MainActor
public final class ComposeOpener {
    let store: MailStore
    /// Compose's one local draft.
    let drafts: DraftStore
    @ObservationIgnored private let sender: any MailSender
    @ObservationIgnored private let attachments: any AttachmentCaching
    @ObservationIgnored private let contacts: (any ContactsProviding)?

    /// A `mailto:` link still to open in compose. It waits here while the sign-in screen, or a sheet that can't close
    /// yet, is up; the main view takes it.
    public private(set) var pendingMailto: MailtoLink?
    /// How many links have arrived, so the views see each one, the same link tapped again included.
    public private(set) var mailtoArrivals = 0
    /// The compose sheet's model made last, which sign-out closes so a photo still loading in it keeps nothing.
    @ObservationIgnored private weak var openCompose: ComposeModel?

    /// - Parameters:
    ///   - contacts: the phone's Contacts, for the suggestions once allowed; nil for none.
    ///   - installHooks: gives the mail what it calls as it ends: `close` before a sign-out erases it, and `forgetLink`
    ///     then and as it starts over. It has no default, so nobody builds an opener that sign-out doesn't reach. The
    ///     hooks hold the opener, so it lives as long as the mail; the opener holds no reference back.
    public init(
        store: MailStore, sender: any MailSender, drafts: DraftStore, attachments: any AttachmentCaching,
        contacts: (any ContactsProviding)?,
        installHooks: (_ close: @escaping @MainActor () -> Void, _ forgetLink: @escaping @MainActor () -> Void) -> Void
    ) {
        self.store = store
        self.sender = sender
        self.drafts = drafts
        self.attachments = attachments
        self.contacts = contacts
        installHooks({ self.openCompose?.close() }, { self.pendingMailto = nil })
    }

    /// A compose sheet: on the kept draft, or a new mail when `draft` is nil.
    public func compose(_ draft: Draft?) -> ComposeModel {
        opened(ComposeModel(
            store: store, sender: sender, drafts: drafts, cache: attachments, draft: draft, contacts: contacts))
    }

    /// A Reply, Reply All or Forward of `item`, filled in by `ReplyRules` from the store alone, so it opens offline.
    public func reply(_ kind: Draft.Kind, to item: ThreadMessage) -> ComposeModel {
        let addresses = (try? store.sendableAddresses()) ?? []
        let draft = ReplyRules.draft(kind, to: item.message, parts: item.bodyParts, addresses: addresses)
        return opened(ComposeModel(
            store: store, sender: sender, drafts: drafts, cache: attachments, prefilled: draft,
            pickFrom: { ReplyRules.from(item.message, addresses: $0) }, contacts: contacts))
    }

    /// Takes in a `mailto:` link, over any still waiting.
    public func open(_ link: MailtoLink) {
        pendingMailto = link
        mailtoArrivals += 1
    }

    /// The link waiting, which then waits no more.
    public func takePendingMailto() -> MailtoLink? {
        defer { pendingMailto = nil }
        return pendingMailto
    }

    /// A new mail filled in from a `mailto:` link.
    public func compose(_ link: MailtoLink) -> ComposeModel {
        opened(ComposeModel(
            store: store, sender: sender, drafts: drafts, cache: attachments, prefilled: link.draft, contacts: contacts))
    }

    private func opened(_ compose: ComposeModel) -> ComposeModel {
        openCompose = compose
        return compose
    }
}
