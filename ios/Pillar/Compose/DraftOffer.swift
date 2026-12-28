import PillarStore
import PillarSync

/// The kept-draft dialog's question, asked when New Mail, Reply, Reply All, Forward or a `mailto:` link finds a
/// draft kept (decision 0062). A reply waits here as its inputs only: no compose sheet is built for it, so nothing
/// watches the send-as list or writes to the draft store until Kyle picks Discard Draft.
@MainActor
struct DraftOffer {
    /// The reply or forward Discard Draft opens; nil for New Mail and a link.
    let reply: (kind: Draft.Kind, item: ThreadMessage)?
    /// The `mailto:` link Discard Draft opens; nil for the others.
    var mailto: MailtoLink?

    /// An unknown send outcome must not be described as unsent mail.
    static func title(unconfirmed: Bool) -> String {
        unconfirmed ? "This mail may have been sent. Continue draft?" : "Carry on with your unsent mail?"
    }

    /// Continue Draft: the kept draft.
    func continueDraft(in mail: MailModel) -> ComposeModel {
        mail.compose(mail.drafts.load(in: mail.store))
    }

    /// Discard Draft: deletes the kept draft, then opens the reply, the link's mail, or a new mail.
    func discardDraft(in mail: MailModel) throws -> ComposeModel {
        if let id = mail.drafts.load(in: mail.store)?.id { try mail.drafts.discard(id: id, in: mail.store) }
        if let mailto { return mail.compose(mailto) }
        guard let reply else { return mail.compose(nil) }
        return mail.reply(reply.kind, to: reply.item)
    }
}
